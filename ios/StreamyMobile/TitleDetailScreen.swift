import SwiftUI

/// A film or series: metadata, where to watch, and Play buttons that open the streaming app.
/// Browsing loads catalog metadata only. Paid Movie of the Night lookups need an explicit action (Get Direct Links
/// or Save), exactly as on the Mac's `CatalogDetail`.
struct TitleDetailScreen: View {
    let title: CatalogTitle
    let workspace: MobileWorkspace
    @AppStorage("catalogCountry") private var country = "IN"
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @AppStorage("visibleServices") private var visible = ServiceSelection.defaultVisible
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
    @State private var expandedSynopsis = false
    @State private var notice: CatalogNotice?
    @Environment(\.horizontalSizeClass) private var sizeClass

    private var catalog: CatalogStore { workspace.catalog }
    private var favorites: FavoritesStore { workspace.favorites }
    private var services: [StreamingService] { ServiceSelection.services(order: serviceOrder, visible: visible) }
    private var regionName: String { Locale.current.localizedString(forRegionCode: country) ?? country }
    private var following: Bool { catalog.followed.contains { $0.key == title.key } }
    private var saved: Bool { favorites.items.contains { $0.title == title.displayTitle } }

    /// Sources the catalog reports for this title, best access type first.
    private var watchSources: [(service: StreamingService, label: String)] { availability?.sources(among: services) ?? [] }

    private func exactLink(for service: StreamingService) -> StreamingDestination? {
        destinationResult?.options.first { SourceMatch.source(for: $0) == service && $0.url != nil }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                header
                if let metadataError {
                    HStack {
                        Label(metadataError, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.secondary)
                        Button("Try Again") { Task { await loadMetadata() } }
                    }
                }
                if let overview = (metadata?.overview?.isEmpty == false ? metadata?.overview : title.overview), !overview.isEmpty { synopsis(overview) }
                whereToWatch
                if let metadata { credits(metadata) }
                if let metadata { titleFacts(metadata) }
                if let error = catalog.error { Label(error, systemImage: "exclamationmark.triangle").font(.footnote).foregroundStyle(.secondary) }
                attribution
            }
            .padding(.top, 8).padding(.bottom, 32)
            .frame(maxWidth: 820, alignment: .leading)
            .padding(.horizontal, Layout.pageInset)
            .frame(maxWidth: .infinity)
        }
        .background(alignment: .top) {
            ContentArtwork(url: title.artwork, service: nil)
                .frame(height: 380).frame(maxWidth: .infinity)
                .blur(radius: 50).opacity(0.5)
                .mask(LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom))
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
        .libraryCanvas()
        .navigationTitle(title.displayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if let link = availability?.link { ShareLink(item: link, subject: Text(title.displayTitle)) }
            }
        }
        .catalogNotice($notice)
        .task(id: title.key) { await loadMetadata() }
        .task(id: "\(title.key):\(country):\(catalog.destinations.revision)") { await loadAvailability() }
    }

    // MARK: Header

    private var factsLine: String {
        var parts = [title.year, title.kindLabel].filter { !$0.isEmpty }
        if let metadata {
            if let minutes = metadata.runtime ?? metadata.episode_run_time?.first, minutes > 0 {
                parts.append(minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m")
            }
            if let seasons = metadata.number_of_seasons { parts.append(seasons == 1 ? "1 season" : "\(seasons) seasons") }
            if let rating = metadata.vote_average, (metadata.vote_count ?? 0) > 0 { parts.append(String(format: "★ %.1f", rating)) }
        }
        return parts.joined(separator: " · ")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .bottom, spacing: 18) {
                ContentArtwork(url: title.artwork, service: nil)
                    .frame(width: sizeClass == .regular ? 170 : 124, height: sizeClass == .regular ? 255 : 186)
                    .clipShape(.rect(cornerRadius: 12, style: .continuous))
                    .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.primary.opacity(0.08)) }
                    .shadow(color: .black.opacity(0.35), radius: 16, y: 8)
                VStack(alignment: .leading, spacing: 8) {
                    Text(title.displayTitle).font(.title.bold()).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        .accessibilityAddTraits(.isHeader)
                    Text(factsLine).font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                    if let genres = metadata?.genres, !genres.isEmpty {
                        Text(genres.prefix(3).map(\.name).joined(separator: ", ")).font(.subheadline).foregroundStyle(.secondary)
                    } else if metadata == nil && metadataLoading {
                        Text("Science Fiction, Adventure").font(.subheadline).redacted(reason: .placeholder).accessibilityHidden(true)
                    }
                    if sizeClass == .regular { watchActions.padding(.top, 8) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if sizeClass != .regular { watchActions }
            if let first = watchSources.first, exactLink(for: first.service) == nil, catalog.destinations.available {
                Text("Find opens \(first.service.displayName) on its search. Get direct links below to open this title exactly.")
                    .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private var watchActions: some View {
        let sources = watchSources
        VStack(alignment: .leading, spacing: 10) {
            if let first = sources.first {
                watchButton(first.service)
            } else if loading {
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Checking where to watch…").font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(minHeight: 50)
            } else {
                Menu {
                    ForEach(services) { service in Button(service.displayName) { NativePlayback.open(service.searchURL(for: title.displayTitle)) } }
                } label: {
                    Label("Search in an App", systemImage: "magnifyingglass").frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.bordered).controlSize(.large)
            }
            HStack(spacing: 10) {
                watchlistMenu
                if !DeviceDirectory.shared.others.isEmpty {
                    Menu {
                        ForEach(DeviceDirectory.shared.others) { device in
                            Button(device.name, systemImage: device.symbol) {
                                playTitleOn(device, preferred: sources.first?.service)
                            }
                        }
                    } label: {
                        Label("Play On", systemImage: "arrow.up.forward.app")
                            .frame(maxWidth: .infinity, minHeight: 26)
                    }
                    .buttonStyle(.bordered).controlSize(.large)
                    .accessibilityHint("Finds the best link and plays this title on another device")
                }
                if title.kind == "tv" {
                    Button { catalog.toggleFollow(title) } label: {
                        Label(following ? "Following" : "Follow", systemImage: following ? "checkmark" : "plus")
                            .frame(maxWidth: .infinity, minHeight: 26)
                    }
                    .buttonStyle(.bordered).controlSize(.large)
                    .accessibilityHint(following ? "Stops following this series" : "Shows upcoming episodes on Home")
                }
            }
        }
        .frame(maxWidth: sizeClass == .regular ? 420 : .infinity)
    }

    private func watchButton(_ service: StreamingService) -> some View {
        let exact = exactLink(for: service) != nil
        return Button { watch(service) } label: {
            HStack(spacing: 10) {
                ServiceBadge(service: service, size: 22)
                Text("\(exact ? "Watch on" : "Find on") \(service.displayName)").fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity, minHeight: 34)
        }
        .buttonStyle(.borderedProminent).controlSize(.large)
        .accessibilityHint(exact ? "Opens this title in \(service.displayName)" : "Opens \(service.displayName) and searches for this title")
    }

    private func watch(_ service: StreamingService) {
        let url = exactLink(for: service)?.url ?? service.searchURL(for: title.displayTitle)
        workspace.history.recordOpened(service: service, url: url, title: title.displayTitle, artwork: title.artwork)
        NativePlayback.open(url)
    }

    private func playTitleOn(_ device: StreamyDevice, preferred: StreamingService? = nil) {
        if let preferred, let url = exactLink(for: preferred)?.url {
            sendURL(url, serviceName: preferred.displayName, to: device)
            return
        }
        if preferred == nil, let first = watchSources.first, let url = exactLink(for: first.service)?.url {
            sendURL(url, serviceName: first.service.displayName, to: device)
            return
        }
        Task {
            let result = await CatalogWatchlist.playOn(title, to: device, in: preferred, catalog: catalog, country: country) { notice = $0 }
            destinationResult = catalog.destinations.cachedResult(title, country: country) ?? destinationResult
            notice = result
        }
    }

    private func sendURL(_ url: URL, serviceName: String, to device: StreamyDevice) {
        Task {
            do {
                try await PlayRequests.send(title: title.displayTitle, url: url, to: device)
                notice = CatalogNotice(text: "Sent to \(device.name) · \(serviceName)")
            } catch {
                notice = CatalogNotice(text: "Couldn’t send to \(device.name): \(error.localizedDescription)", isConfirmation: false)
            }
        }
    }

    private var watchlistMenu: some View {
        let sharedLists = SharedWatchlistStore.shared.watchlists
        let partyStore = WatchPartyStore.shared
        let defaultSvc = watchSources.first?.service ?? services.first ?? .youtube
        return Menu {
            if let party = partyStore.party {
                Section("Watch Party") {
                    Button {
                        let url = exactLink(for: defaultSvc)?.url ?? defaultSvc.searchURL(for: title.displayTitle)
                        Task {
                            await partyStore.addToQueue(
                                title: title.displayTitle,
                                mediaUrl: url.absoluteString,
                                service: defaultSvc,
                                posterUrl: title.artwork?.absoluteString,
                                playNow: false
                            )
                            notice = CatalogNotice(text: "Queued in \(party.displayName)")
                        }
                    } label: {
                        Label("Add to \(party.displayName)", systemImage: "person.2.wave.2")
                    }
                }
            }
            if !sharedLists.isEmpty {
                Section("Shared Watchlists") {
                    ForEach(sharedLists.prefix(8)) { list in
                        Button {
                            let url = exactLink(for: defaultSvc)?.url ?? defaultSvc.searchURL(for: title.displayTitle)
                            Task {
                                if let res = await SharedWatchlistStore.shared.addItem(
                                    watchlistID: list.id,
                                    title: title.displayTitle,
                                    url: url,
                                    service: defaultSvc,
                                    posterURL: title.artwork,
                                    tmdbID: Int64(title.id),
                                    mediaType: title.kind == "movie" ? "movie" : "tv"
                                ) {
                                    notice = CatalogNotice(text: res.duplicate ? "Already in \(list.name)" : "Added to \(list.name)")
                                }
                            }
                        } label: {
                            Label(list.name, systemImage: "person.2")
                        }
                    }
                }
            }
            if !watchSources.isEmpty {
                Section("Personal Watchlist") {
                    ForEach(watchSources, id: \.service) { entry in Button(entry.service.displayName) { save(in: entry.service) } }
                }
            }
            Menu("Other Source") {
                ForEach(services) { service in Button(service.displayName) { save(in: service) } }
            }
        } label: {
            Label(saved ? "Saved" : "Save", systemImage: saved ? "bookmark.fill" : "bookmark")
                .frame(maxWidth: .infinity, minHeight: 26)
        }
        .buttonStyle(.bordered).controlSize(.large)
        .accessibilityLabel(saved ? "Saved to Watchlist" : "Save to Watchlist")
    }

    private func save(in service: StreamingService) {
        let requestedCountry = country
        Task {
            notice = await CatalogWatchlist.save(title, in: service, catalog: catalog, favorites: favorites, country: requestedCountry, onProgress: { notice = $0 })
            // Show the links the save just fetched.
            if country == requestedCountry { destinationResult = catalog.destinations.cachedResult(title, country: requestedCountry) ?? destinationResult }
        }
    }

    // MARK: Sections

    private func synopsis(_ overview: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let tagline = metadata?.tagline, !tagline.isEmpty { Text(tagline).font(.headline).italic().foregroundStyle(.secondary) }
            Text(overview).font(.body).lineSpacing(2).lineLimit(expandedSynopsis ? nil : 5).textSelection(.enabled)
            if overview.count > 240 {
                Button(expandedSynopsis ? "Show Less" : "Show More") { withAnimation(.snappy) { expandedSynopsis.toggle() } }
                    .font(.subheadline.weight(.medium))
            }
        }
    }

    private var whereToWatch: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "Where to Watch", detail: regionName) {
                if loading || linksLoading { ProgressView().controlSize(.small) }
            }
            if let result = destinationResult, !result.options.isEmpty {
                VStack(spacing: 8) { ForEach(result.options) { destinationRow($0) } }
                Text(result.stale ? "Saved links · may be out of date" : "Links checked \(result.fetchedAt.formatted(.relative(presentation: .named)))")
                    .font(.footnote).foregroundStyle(.secondary)
                if let note = result.note { Text(note).font(.footnote).foregroundStyle(.secondary) }
            } else if availability != nil {
                let groups = providerGroups
                if groups.matched.isEmpty && groups.other.isEmpty {
                    Text("No streaming services are listed for \(regionName).").font(.subheadline).foregroundStyle(.secondary)
                }
                VStack(spacing: 8) { ForEach(groups.matched, id: \.service) { serviceRow($0.service, access: $0.access) } }
                if !groups.other.isEmpty {
                    Text("Also available from " + groups.other.map { "\($0.name) (\($0.access.joined(separator: ", ").lowercased()))" }.formatted(.list(type: .and)) + ".")
                        .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let error {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.secondary)
                    Button("Try Again") { Task { await loadAvailability() } }
                }
            }
            if let linksError { Label(linksError, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.secondary) }
            if catalog.destinations.available {
                Button {
                    Task { await checkStreamingLinks(refresh: destinationResult != nil) }
                } label: {
                    Label(StreamyAccount.shared.user == nil ? "Sign In to Get Direct Links"
                          : destinationResult == nil ? "Get Direct Links to This Title" : "Refresh Direct Links", systemImage: "link")
                        .font(.subheadline.weight(.medium))
                }
                .disabled(linksLoading || StreamyAccount.shared.isSigningIn)
                .accessibilityHint(StreamyAccount.shared.user == nil ? "Direct links need a Streamy account. Opens sign-in."
                                   : "Looks up direct links to this title, using one request to the links service")
            }
            if let link = availability?.link {
                Button { NativePlayback.open(link) } label: {
                    Label("All Providers", systemImage: "safari").font(.subheadline.weight(.medium))
                }
                .accessibilityHint("Opens every provider’s page for this title in Safari")
            }
        }
    }

    /// Providers merged per service, so one service never appears as several near-identical rows.
    private var providerGroups: (matched: [(service: StreamingService, access: [String])], other: [(name: String, access: [String])]) {
        guard let availability else { return ([], []) }
        var matched: [(service: StreamingService, access: [String])] = []
        var other: [(name: String, access: [String])] = []
        for (label, providers) in [("Subscription", availability.flatrate), ("Free", availability.free), ("With ads", availability.ads), ("Rent", availability.rent), ("Buy", availability.buy)] {
            for provider in providers ?? [] {
                if let service = services.first(where: { $0.matchesWatchProvider(provider.provider_name) }) {
                    if let index = matched.firstIndex(where: { $0.service == service }) {
                        if !matched[index].access.contains(label) { matched[index].access.append(label) }
                    } else { matched.append((service, [label])) }
                } else if let index = other.firstIndex(where: { $0.name == provider.provider_name }) {
                    if !other[index].access.contains(label) { other[index].access.append(label) }
                } else { other.append((provider.provider_name, [label])) }
            }
        }
        return (matched, other)
    }

    private func providerText(_ name: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.subheadline.weight(.semibold))
            Text(label).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func serviceRow(_ service: StreamingService, access: [String]) -> some View {
        let exact = exactLink(for: service) != nil
        return HStack(spacing: 12) {
            ServiceBadge(service: service, size: 34)
            providerText(service.displayName, access.joined(separator: " · "))
            Spacer()
            if !DeviceDirectory.shared.others.isEmpty {
                Menu {
                    ForEach(DeviceDirectory.shared.others) { device in
                        Button(device.name, systemImage: device.symbol) { playTitleOn(device, preferred: service) }
                    }
                } label: {
                    Image(systemName: "arrow.up.forward.app").frame(width: 32, height: 32)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Play \(service.displayName) on another device")
            }
            Button(exact ? "Watch" : "Find") { watch(service) }
                .buttonStyle(.bordered)
                .accessibilityLabel("\(exact ? "Watch on" : "Find on") \(service.displayName)")
        }
        .padding(10)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func destinationRow(_ option: StreamingDestination) -> some View {
        let source = SourceMatch.source(for: option)
        return HStack(spacing: 12) {
            if let source { ServiceBadge(service: source, size: 34) }
            else { Image(systemName: "play.tv").frame(width: 34).foregroundStyle(.secondary).accessibilityHidden(true) }
            providerText(option.service.name, option.description)
            Spacer(minLength: 4)
            if let source, let url = option.url {
                Button {
                    let added = favorites.add(title: title.displayTitle, service: source, url: url, artwork: title.artwork)
                    notice = CatalogNotice(text: added ? "Saved the exact link to your Watchlist." : (favorites.lastError ?? "Already in your Watchlist."),
                                           isConfirmation: added || favorites.lastError == nil)
                } label: {
                    Image(systemName: favorites.contains(url: url) ? "bookmark.fill" : "bookmark").frame(width: 32, height: 32)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Save \(option.service.name) link")
            }
            if let url = option.url, !DeviceDirectory.shared.others.isEmpty {
                Menu {
                    ForEach(DeviceDirectory.shared.others) { device in
                        Button(device.name, systemImage: device.symbol) { sendURL(url, serviceName: option.service.name, to: device) }
                    }
                } label: {
                    Image(systemName: "arrow.up.forward.app").frame(width: 32, height: 32)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Play \(option.service.name) link on another device")
            }
            Button("Open") { if let url = option.url { NativePlayback.open(url) } }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("Open in \(option.service.name)")
        }
        .padding(10)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func credits(_ details: CatalogMetadata) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader("Cast")
            if details.cast.isEmpty { Text("No cast is listed for this title.").font(.subheadline).foregroundStyle(.secondary) }
            else {
                Shelf(spacing: 12) {
                    ForEach(Array(details.cast.prefix(30).enumerated()), id: \.offset) { _, person in
                        VStack(alignment: .leading, spacing: 5) {
                            AsyncImage(url: person.artwork) { phase in
                                if let image = phase.image { image.resizable().aspectRatio(contentMode: .fill) }
                                else { Rectangle().fill(.quaternary).overlay { Image(systemName: "person.fill").font(.largeTitle).foregroundStyle(.secondary) } }
                            }
                            .frame(width: 92, height: 124).clipped().clipShape(.rect(cornerRadius: 10, style: .continuous))
                            .accessibilityHidden(true)
                            Text(person.name).font(.footnote.weight(.semibold)).lineLimit(2)
                            Text(person.description).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                        .frame(width: 92, alignment: .topLeading)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel([person.name, person.description].filter { !$0.isEmpty }.joined(separator: ", "))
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
                            }
                            .font(.subheadline)
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .padding(.top, 10)
                }
                .font(.subheadline.weight(.medium))
            }
        }
    }

    private func titleFacts(_ details: CatalogMetadata) -> some View {
        let directors = details.crew.filter { $0.job == "Director" }.map(\.name)
        var rows: [(String, String)] = []
        func add(_ label: String, _ values: [String]?) {
            if let values, !values.isEmpty { rows.append((label, values.joined(separator: ", "))) }
        }
        add("Created by", details.created_by?.map(\.name))
        add("Directed by", directors)
        if let seasons = details.number_of_seasons { rows.append(("Series", "\(seasons) seasons · \(details.number_of_episodes ?? 0) episodes")) }
        if let rating = details.vote_average, let votes = details.vote_count, votes > 0 {
            rows.append(("Audience rating", String(format: "%.1f / 10 from %d votes", rating, votes)))
        }
        if let status = details.status { rows.append(("Status", status)) }
        add("Languages", details.spoken_languages?.map(\.name))
        add("Countries", details.production_countries?.map(\.name))
        add("Production", details.production_companies?.map(\.name))
        return VStack(alignment: .leading, spacing: 12) {
            SectionHeader("Details")
            VStack(alignment: .leading, spacing: 10) {
                ForEach(rows, id: \.0) { label, value in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(label).font(.footnote).foregroundStyle(.secondary)
                        Text(value).font(.subheadline).textSelection(.enabled)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private var attribution: some View {
        Text("Catalog data from TMDB. Availability by JustWatch. Direct links by Movie of the Night.")
            .font(.caption).foregroundStyle(.tertiary)
    }

    // MARK: Loading

    private func loadMetadata() async {
        if let cached = catalog.cachedMetadata(for: title) { metadata = cached; metadataLoading = false; metadataError = nil; return }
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
        error = nil
        if let cached = catalog.cachedAvailability(for: title, country: requestedCountry) { availability = cached.value; loading = false; return }
        loading = true; availability = nil
        defer { if loadID == id { loading = false } }
        do {
            let result = try await catalog.availability(for: title, country: requestedCountry)
            guard !Task.isCancelled, loadID == id, country == requestedCountry else { return }
            availability = result
        } catch { if !Task.isCancelled && loadID == id { self.error = error.localizedDescription } }
    }

    /// Only called from the explicit Get Direct Links button, never a view lifecycle task.
    private func checkStreamingLinks(refresh: Bool) async {
        guard !linksLoading else { return }
        // Direct links come from Movie of the Night through Streamy's backend, which needs an account (as on the web).
        if StreamyAccount.shared.user == nil {
            await StreamyAccount.shared.signIn()
            guard StreamyAccount.shared.user != nil else { return }
        }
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
