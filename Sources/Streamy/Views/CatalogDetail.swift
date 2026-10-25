import AppKit
import SwiftUI

/// Browsing loads catalog metadata only. Paid link checks require an explicit button action.
struct CatalogDetail: View {
    let title: CatalogTitle
    let catalog: CatalogStore
    let store: WebViewStore
    let favorites: FavoritesStore
    @AppStorage("catalogCountry") private var country = "IN"
    @State private var availability: RegionalAvailability?
    @State private var destinationResult: DestinationResult?
    @State private var metadata: CatalogMetadata?
    @State private var metadataLoading = true
    @State private var metadataError: String?
    @State private var linksLoading = false
    @State private var linksError: String?
    @State private var linksID = UUID()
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
                    if metadataLoading { ProgressView("Loading details…").controlSize(.small) }
                    if let metadataError {
                        HStack {
                            Text(metadataError).font(.callout).foregroundStyle(.secondary)
                            Button("Retry Details") { Task { await loadMetadata() } }
                        }
                    }
                    if let overview = (metadata?.overview?.isEmpty == false ? metadata?.overview : title.overview), !overview.isEmpty { synopsis(overview) }
                    if let metadata { titleFacts(metadata) }
                    whereToWatch
                    if let metadata { credits(metadata) }
                    if let savedMessage { Label(savedMessage, systemImage: "checkmark.circle").font(.callout).foregroundStyle(.secondary) }
                    if let error = catalog.error { Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.secondary) }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .frame(width: 720, height: 760)
        .task(id: title.key) { await loadMetadata() }
        .task(id: "\(title.key):\(country):\(catalog.destinations.revision)") { await loadAvailability() }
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

    private func titleFacts(_ details: CatalogMetadata) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let tagline = details.tagline, !tagline.isEmpty { Text(tagline).italic().foregroundStyle(.secondary) }
            if let genres = details.genres, !genres.isEmpty { Text(genres.map(\.name).joined(separator: " · ")).font(.callout.weight(.medium)) }
            if let minutes = details.runtime ?? details.episode_run_time?.first, minutes > 0 {
                LabeledContent(title.kind == "tv" ? "Episode runtime" : "Runtime", value: "\(minutes) min")
            }
            if let seasons = details.number_of_seasons {
                LabeledContent("Series", value: "\(seasons) seasons · \(details.number_of_episodes ?? 0) episodes")
            }
            if let rating = details.vote_average, (details.vote_count ?? 0) > 0 {
                LabeledContent("Audience rating", value: String(format: "%.1f / 10 · %d votes", rating, details.vote_count ?? 0))
            }
            if let status = details.status { LabeledContent("Status", value: status) }
            if let creators = details.created_by, !creators.isEmpty { LabeledContent("Created by", value: creators.map(\.name).joined(separator: ", ")) }
            let directors = details.crew.filter { $0.job == "Director" }.map(\.name)
            if !directors.isEmpty { LabeledContent("Directed by", value: directors.joined(separator: ", ")) }
            if let languages = details.spoken_languages, !languages.isEmpty { LabeledContent("Languages", value: languages.map(\.name).joined(separator: ", ")) }
            if let countries = details.production_countries, !countries.isEmpty { LabeledContent("Production countries", value: countries.map(\.name).joined(separator: ", ")) }
            if let companies = details.production_companies, !companies.isEmpty { LabeledContent("Production", value: companies.map(\.name).joined(separator: ", ")) }
        }
        .font(.callout).textSelection(.enabled)
    }

    private func credits(_ details: CatalogMetadata) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader("Cast", detail: "\(details.cast.count)")
            if details.cast.isEmpty { Text("No cast is listed for this title.").font(.callout).foregroundStyle(.secondary) }
            else {
                Shelf {
                    ForEach(Array(details.cast.enumerated()), id: \.offset) { _, person in
                        VStack(alignment: .leading, spacing: 5) {
                            AsyncImage(url: person.artwork) { image in image.resizable().scaledToFill() } placeholder: {
                                Rectangle().fill(.quaternary).overlay { Image(systemName: "person.fill").font(.largeTitle).foregroundStyle(.secondary) }
                            }
                            .frame(width: 112, height: 168).clipped().clipShape(.rect(cornerRadius: 8))
                            .accessibilityHidden(true)
                            Text(person.name).font(.callout.weight(.medium)).lineLimit(2)
                            Text(person.description).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                        }
                        .frame(width: 112, alignment: .topLeading)
                        .help([person.name, person.description].filter { !$0.isEmpty }.joined(separator: " · "))
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            if !details.crew.isEmpty {
                DisclosureGroup("Full Crew (\(details.crew.count))") {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(Array(details.crew.enumerated()), id: \.offset) { _, person in
                            HStack(alignment: .top) {
                                Text(person.name).fontWeight(.medium)
                                Spacer()
                                Text(person.description).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
                            }.font(.callout)
                        }
                    }.padding(.top, 10)
                }
            }
        }
    }

    private var whereToWatch: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Where to Watch", detail: regionName) {
                if loading || linksLoading { ProgressView().controlSize(.small) }
            }
            HStack {
                Button(destinationResult == nil ? "Check Streaming Links" : "Refresh Streaming Links") {
                    Task { await checkStreamingLinks(refresh: destinationResult != nil) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(linksLoading || !catalog.destinations.configured)
                if !catalog.destinations.configured { SettingsLink { Text("Add Key…") } }
            }
            Text("Checks Movie of the Night only when you click. A new check uses up to 1 API request; saved links can be viewed without a request.")
                .font(.caption).foregroundStyle(.secondary)
            if let linksError { Label(linksError, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary) }
            if let result = destinationResult {
                VStack(spacing: 6) { ForEach(result.options) { option in destinationRow(option) } }
                if result.options.isEmpty { Text("No links are saved for \(regionName).").font(.callout).foregroundStyle(.secondary) }
                Text(result.stale ? "Saved links · may be out of date" : "Links checked \(result.fetchedAt.formatted(.relative(presentation: .named)))")
                    .font(.caption).foregroundStyle(.secondary)
                if let note = result.note { Text(note).font(.caption).foregroundStyle(.secondary) }
            } else if let availability {
                VStack(spacing: 6) {
                    providerRows("Subscription", availability.flatrate)
                    providerRows("Free", availability.free)
                    providerRows("With ads", availability.ads)
                    providerRows("Rent", availability.rent)
                    providerRows("Buy", availability.buy)
                }
                Text("Reported providers from the catalog. Find opens a source search; check streaming links for exact destinations.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary)
                    Button("Retry Providers") { Task { await loadAvailability() } }
                }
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

    private func loadMetadata() async {
        metadata = nil; metadataLoading = true; metadataError = nil
        defer { metadataLoading = false }
        do { let result = try await catalog.metadata(for: title); try Task.checkCancellation(); metadata = result }
        catch { if !Task.isCancelled { metadataError = error.localizedDescription } }
    }

    private func loadAvailability() async {
        let id = UUID(); loadID = id
        let requestedCountry = country
        linksID = UUID(); linksLoading = false; linksError = nil
        destinationResult = catalog.destinations.cachedResult(title, country: requestedCountry)
        loading = true; error = nil; availability = nil
        defer { if loadID == id { loading = false } }
        do {
            let result = try await catalog.availability(for: title, country: requestedCountry)
            guard !Task.isCancelled, loadID == id, country == requestedCountry else { return }
            availability = result
        } catch { if !Task.isCancelled && loadID == id { self.error = error.localizedDescription } }
    }

    /// Only called from the explicit streaming-links button, never a view lifecycle task.
    private func checkStreamingLinks(refresh: Bool) async {
        guard !linksLoading else { return }
        let id = UUID(); linksID = id
        let requestedCountry = country
        linksLoading = true; linksError = nil
        defer { if linksID == id { linksLoading = false } }
        do {
            let result = try await catalog.destinations.lookup(title, country: requestedCountry, refresh: refresh)
            guard !Task.isCancelled, linksID == id, country == requestedCountry else { return }
            destinationResult = result
        } catch { if !Task.isCancelled && linksID == id { linksError = error.localizedDescription } }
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
