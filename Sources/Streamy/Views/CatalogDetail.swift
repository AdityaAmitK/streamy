import AppKit
import SwiftUI

/// Browsing loads catalog metadata only. Paid link checks require an explicit action: checking links or saving.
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
    @State private var notice: CatalogNotice?
    @Environment(\.dismiss) private var dismiss

    /// Fits inside the window it is presented from, up to a comfortable reading size.
    @State private var sheetSize: CGSize = {
        let window = (NSApp.keyWindow ?? NSApp.mainWindow)?.frame.size ?? CGSize(width: 1280, height: 860)
        return CGSize(width: max(520, min(760, window.width - 60)), height: max(460, min(780, window.height - 70)))
    }()

    private var regionName: String { Locale.current.localizedString(forRegionCode: country) ?? country }
    private var following: Bool { catalog.followed.contains { $0.key == title.key } }

    /// Enabled sources the catalog reports for this title, best access type first.
    private var watchSources: [(service: StreamingService, label: String)] {
        availability?.sources(among: store.services) ?? []
    }

    private func exactLink(for service: StreamingService) -> StreamingDestination? {
        destinationResult?.options.first { store.source(for: $0) == service && $0.url != nil }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                header
                if let metadataError {
                    HStack {
                        Label(metadataError, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary)
                        Button("Try Again") { Task { await loadMetadata() } }
                    }
                }
                if let overview = (metadata?.overview?.isEmpty == false ? metadata?.overview : title.overview), !overview.isEmpty { synopsis(overview) }
                whereToWatch
                if let metadata { credits(metadata) }
                if let metadata { titleFacts(metadata) }
                if let error = catalog.error { Label(error, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.secondary) }
            }
            .padding(28)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(alignment: .top) {
            ContentArtwork(url: title.artwork, service: nil)
                .frame(height: 300).frame(maxWidth: .infinity)
                .blur(radius: 60).opacity(0.45)
                .mask(LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom))
                .allowsHitTesting(false)
        }
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.callout.weight(.bold)).foregroundStyle(.secondary)
                    .frame(width: 28, height: 28).background(.regularMaterial, in: Circle())
            }
            .buttonStyle(PressableButtonStyle())
            .keyboardShortcut(.cancelAction)
            .padding(14)
            .help("Close").accessibilityLabel("Close")
        }
        .catalogNotice($notice)
        .frame(width: sheetSize.width, height: sheetSize.height)
        .task(id: title.key) { await loadMetadata() }
        .task(id: "\(title.key):\(country):\(catalog.destinations.revision)") { await loadAvailability() }
        .sheet(isPresented: $showsGuide) { if let link = availability?.link { CatalogWatchGuide(url: link, store: store, onOpen: { dismiss() }) } }
    }

    private var factsLine: String {
        var parts = [title.year, title.kindLabel].filter { !$0.isEmpty }
        if let metadata {
            if let minutes = metadata.runtime ?? metadata.episode_run_time?.first, minutes > 0 {
                parts.append(minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m")
            }
            if let seasons = metadata.number_of_seasons { parts.append(seasons == 1 ? "1 season" : "\(seasons) seasons") }
            if let rating = metadata.vote_average, (metadata.vote_count ?? 0) > 0 { parts.append(String(format: "★ %.1f", rating)) }
        }
        return parts.joined(separator: "  ·  ")
    }

    private var header: some View {
        HStack(alignment: .bottom, spacing: 24) {
            ContentArtwork(url: title.artwork, service: nil)
                .frame(width: 160, height: 240)
                .clipShape(.rect(cornerRadius: 12, style: .continuous))
                .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.primary.opacity(0.08)) }
                .shadow(color: .black.opacity(0.35), radius: 16, y: 8)
            VStack(alignment: .leading, spacing: 10) {
                Text(title.displayTitle).font(.system(size: 30, weight: .bold)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Text(factsLine).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                if let genres = metadata?.genres, !genres.isEmpty {
                    Text(genres.prefix(3).map(\.name).joined(separator: ", ")).font(.callout).foregroundStyle(.secondary)
                } else if metadata == nil && metadataLoading {
                    Text("Science Fiction, Adventure").font(.callout).redacted(reason: .placeholder).accessibilityHidden(true)
                }
                watchActions.padding(.top, 8)
                if let first = watchSources.first, exactLink(for: first.service) == nil, catalog.destinations.available {
                    Text("Find opens \(first.service.displayName) and searches for this title. Get direct links below to open it exactly.")
                        .font(.callout).foregroundStyle(.primary.opacity(0.72)).fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.trailing, 30)
        }
    }

    @ViewBuilder private var watchActions: some View {
        let sources = watchSources
        HStack(spacing: 10) {
            if let first = sources.first {
                // The one primary action; every service, including this one, is listed under Where to Watch.
                watchButton(first.service, prominent: true)
            } else if loading {
                ProgressView().controlSize(.small)
                Text("Checking where to watch…").font(.callout).foregroundStyle(.secondary)
            } else {
                Menu {
                    ForEach(store.services) { service in Button(service.displayName) { store.searchTitle(title.displayTitle, in: service); dismiss() } }
                } label: { Label("Search in a Source", systemImage: "magnifyingglass") }
                .fixedSize().controlSize(.large)
            }
            if title.kind == "tv" {
                Button { catalog.toggleFollow(title) } label: {
                    Label(following ? "Following" : "Follow", systemImage: following ? "checkmark" : "plus")
                }
                .controlSize(.large)
                .help(following ? "Stop following this series" : "Show upcoming episodes on Home")
            }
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
                }
                .fixedSize().controlSize(.large)
                .help("Finds the best link and plays this title on another device")
            }
            if let first = sources.first {
                watchPartyControl(defaultService: first.service)
            }
        }
    }

    @ViewBuilder
    private func watchPartyControl(defaultService: StreamingService) -> some View {
        let wp = WatchPartyStore.shared
        let shared = SharedWatchlistStore.shared
        if wp.isInParty || !shared.watchlists.isEmpty || !wp.savedRooms.isEmpty {
            Menu {
                if let active = wp.party, active.isActive {
                    Button {
                        queueInWatchParty(code: active.code, on: defaultService, playNow: false)
                    } label: {
                        Label("Add to \(active.displayName) Queue", systemImage: "text.badge.plus")
                    }
                    Button {
                        queueInWatchParty(code: active.code, on: defaultService, playNow: true)
                    } label: {
                        Label("Play Now in \(active.displayName)", systemImage: "play.fill")
                    }
                    Divider()
                }
                if !shared.watchlists.isEmpty {
                    ForEach(shared.watchlists.prefix(8)) { list in
                        Button {
                            addToSharedWatchlist(list, on: defaultService)
                        } label: {
                            Label("Add to \(list.name)", systemImage: "person.2")
                        }
                    }
                    Divider()
                }
                Button {
                    startWatchParty(on: defaultService)
                } label: {
                    Label("New Watch Party", systemImage: "person.2.wave.2.fill")
                }
            } label: {
                Label(wp.isInParty ? "Add to Party" : "Watch Together",
                      systemImage: "person.2.wave.2.fill")
            }
            .controlSize(.large)
            .help("Add to a Shared Watchlist or start a Watch Party")
        } else {
            Button { startWatchParty(on: defaultService) } label: {
                Label("Watch Party", systemImage: "person.2.wave.2.fill")
            }
            .controlSize(.large)
            .help("Watch this title together with synced playback, chat, and voice")
        }
    }

    private func addToSharedWatchlist(_ list: SharedWatchlistSummary, on service: StreamingService) {
        let exact = exactLink(for: service)
        let targetURL = exact?.url ?? service.searchURL(for: title.displayTitle)
        Task {
            _ = await SharedWatchlistStore.shared.addItem(
                watchlistID: list.id,
                title: title.displayTitle,
                url: targetURL,
                service: service,
                posterURL: title.artwork,
                tmdbID: Int64(title.id),
                mediaType: title.kind == "movie" ? "movie" : "tv"
            )
        }
    }

    private func queueInWatchParty(code: String, on service: StreamingService, playNow: Bool) {
        let exact = exactLink(for: service)
        let targetURL = exact?.url ?? service.homeURL
        let posterURL = title.artwork?.absoluteString
        if playNow {
            if let exact { store.openDestination(exact) }
            else { store.searchTitle(title.displayTitle, in: service) }
        }
        WatchPartyStore.shared.isPresented = true
        Task {
            await WatchPartyStore.shared.addToQueue(
                code: code,
                title: title.displayTitle,
                mediaUrl: targetURL.absoluteString,
                service: service,
                posterUrl: posterURL,
                playNow: playNow
            )
        }
        if playNow { dismiss() }
    }

    private func startWatchParty(on service: StreamingService) {
        let exact = exactLink(for: service)
        let targetURL = exact?.url ?? service.homeURL
        let posterURL = title.artwork?.absoluteString
        if let exact { store.openDestination(exact) }
        else { store.searchTitle(title.displayTitle, in: service) }
        WatchPartyStore.shared.isPresented = true
        Task {
            await WatchPartyStore.shared.createParty(
                name: title.displayTitle,
                title: title.displayTitle,
                mediaUrl: targetURL.absoluteString,
                service: service,
                posterUrl: posterURL,
                positionSec: 0,
                isPlaying: false
            )
        }
        dismiss()
    }

    private func watchButton(_ service: StreamingService, prominent: Bool) -> some View {
        let exact = exactLink(for: service) != nil
        return Button { watch(service) } label: {
            HStack(spacing: 8) {
                ServiceBadge(service: service, size: 18)
                Text("\(exact ? "Watch on" : "Find on") \(service.displayName)").fontWeight(.semibold)
            }
            .padding(.horizontal, 4)
        }
        .buttonStyle(.borderedProminent).controlSize(.large)
        .help(exact ? "Opens this title in \(service.displayName)" : "Opens \(service.displayName) and searches for this title")
    }

    private func watch(_ service: StreamingService) {
        if let option = exactLink(for: service) { store.openDestination(option) }
        else { store.searchTitle(title.displayTitle, in: service) }
        dismiss()
    }

    private var watchlistMenu: some View {
        let saved = favorites.items.contains { $0.title == title.displayTitle }
        let shared = SharedWatchlistStore.shared.watchlists
        let defaultSvc = watchSources.first?.service ?? store.services.first ?? .youtube
        return Menu {
            if !shared.isEmpty {
                Section("Shared Watchlists") {
                    ForEach(shared.prefix(8)) { list in
                        Button {
                            addToSharedWatchlist(list, on: defaultSvc)
                            notice = CatalogNotice(text: "Added to \(list.name)")
                        } label: {
                            Label(list.name, systemImage: "person.2")
                        }
                    }
                }
            }
            Section("Personal Watchlist") {
                ForEach(watchSources, id: \.service) { entry in
                    Button(entry.service.displayName) { save(in: entry.service) }
                }
                if !watchSources.isEmpty { Divider() }
                Menu("Other Source") {
                    ForEach(store.services) { service in Button(service.displayName) { save(in: service) } }
                }
            }
        } label: { Label(saved ? "Saved" : "Save", systemImage: saved ? "bookmark.fill" : "bookmark") }
        .menuIndicator(.hidden).fixedSize().controlSize(.large)
        .help(saved ? "In your watchlist" : "Save to Personal or Shared Watchlist")
        .accessibilityLabel("Save to Watchlist")
    }

    private func save(in service: StreamingService) {
        let requestedCountry = country
        Task {
            notice = await CatalogWatchlist.save(title, in: service, catalog: catalog, store: store, favorites: favorites,
                                                 country: requestedCountry, onProgress: { notice = $0 })
            // Show the links the save just fetched.
            if country == requestedCountry { destinationResult = catalog.destinations.cachedResult(title, country: requestedCountry) ?? destinationResult }
        }
    }

    private func synopsis(_ overview: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let tagline = metadata?.tagline, !tagline.isEmpty { Text(tagline).font(.headline).italic().foregroundStyle(.secondary) }
            Text(overview).font(.body).lineSpacing(3).lineLimit(expandedSynopsis ? nil : 4).textSelection(.enabled)
            if overview.count > 280 {
                Button(expandedSynopsis ? "Show Less" : "Show More") { withAnimation(.snappy) { expandedSynopsis.toggle() } }
                    .buttonStyle(.borderless).font(.callout.weight(.medium))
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
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 8) {
                ForEach(rows, id: \.0) { label, value in
                    GridRow {
                        Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                        Text(value)
                    }
                }
            }
            .font(.callout).textSelection(.enabled)
        }
    }

    private func credits(_ details: CatalogMetadata) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            SectionHeader("Cast")
            if details.cast.isEmpty { Text("No cast is listed for this title.").font(.callout).foregroundStyle(.secondary) }
            else {
                Shelf(spacing: 14) {
                    ForEach(Array(details.cast.enumerated()), id: \.offset) { _, person in
                        VStack(alignment: .leading, spacing: 5) {
                            CachedImage(url: person.artwork) {
                                Rectangle().fill(.quaternary).overlay { Image(systemName: "person.fill").font(.largeTitle).foregroundStyle(.secondary) }
                            }
                            .frame(width: 104, height: 140).clipped().clipShape(.rect(cornerRadius: 10, style: .continuous))
                            .accessibilityHidden(true)
                            Text(person.name).font(.callout.weight(.medium)).lineLimit(2)
                            Text(person.description).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                        }
                        .frame(width: 104, alignment: .topLeading)
                        .help([person.name, person.description].filter { !$0.isEmpty }.joined(separator: " · "))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel([person.name, person.description].filter { !$0.isEmpty }.joined(separator: ", "))
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Cast")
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
            if let result = destinationResult, !result.options.isEmpty {
                VStack(spacing: 6) { ForEach(result.options) { option in destinationRow(option) } }
                Text(result.stale ? "Saved links · may be out of date" : "Links checked \(result.fetchedAt.formatted(.relative(presentation: .named)))")
                    .font(.subheadline).foregroundStyle(.secondary)
                if let note = result.note { Text(note).font(.subheadline).foregroundStyle(.secondary) }
            } else if availability != nil {
                let groups = providerGroups
                if groups.matched.isEmpty && groups.other.isEmpty {
                    Text("No streaming services are listed for \(regionName).").font(.callout).foregroundStyle(.secondary)
                }
                VStack(spacing: 6) {
                    ForEach(groups.matched, id: \.service) { entry in serviceRow(entry.service, access: entry.access) }
                }
                if !groups.other.isEmpty {
                    Text("Also available from " + groups.other.map { "\($0.name) (\($0.access.joined(separator: ", ").lowercased()))" }.formatted(.list(type: .and)) + ".")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let error {
                HStack {
                    Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary)
                    Button("Try Again") { Task { await loadAvailability() } }
                }
            }
            if let linksError { Label(linksError, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary) }
            HStack(spacing: 16) {
                if availability?.link != nil {
                    Button("All Providers…") { showsGuide = true }
                        .help("Browse every provider's page for this title")
                }
                if catalog.destinations.available {
                    Button(destinationResult == nil ? "Get Direct Links to This Title" : "Refresh Direct Links") {
                        Task { await checkStreamingLinks(refresh: destinationResult != nil) }
                    }
                    .disabled(linksLoading)
                    .help("Looks up direct links to this title (uses one request to the links service)")
                }
            }
            .buttonStyle(.link).font(.callout.weight(.medium))
        }
    }

    /// Providers merged per service, so one service never appears as several near-identical rows.
    private var providerGroups: (matched: [(service: StreamingService, access: [String])], other: [(name: String, access: [String])]) {
        guard let availability else { return ([], []) }
        var matched: [(service: StreamingService, access: [String])] = []
        var other: [(name: String, access: [String])] = []
        for (label, providers) in [("Subscription", availability.flatrate), ("Free", availability.free), ("With ads", availability.ads), ("Rent", availability.rent), ("Buy", availability.buy)] {
            for provider in providers ?? [] {
                if let service = store.services.first(where: { $0.matchesWatchProvider(provider.provider_name) }) {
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

    private func serviceRow(_ service: StreamingService, access: [String]) -> some View {
        let exact = exactLink(for: service) != nil
        let primary = watchSources.first?.service == service
        return HStack(spacing: 12) {
            ServiceBadge(service: service, size: 32)
            providerText(service.displayName, access.joined(separator: " · "))
            Spacer()
            if !DeviceDirectory.shared.others.isEmpty {
                Menu {
                    ForEach(DeviceDirectory.shared.others) { device in
                        Button(device.name, systemImage: device.symbol) { playTitleOn(device, preferred: service) }
                    }
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Play \(service.displayName) on another device")
                .accessibilityLabel("Play \(service.displayName) on another device")
            }
            if primary {
                // Already the main button above; repeating it here read as two different actions.
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                    .help("The \(exact ? "Watch" : "Find") button above opens this service")
                    .accessibilityLabel("Opened by the main button")
            } else {
                Button(exact ? "Watch" : "Find") { watch(service) }
                    .controlSize(.large)
                    .help(exact ? "Opens this title in \(service.displayName)" : "Opens \(service.displayName) and searches for this title")
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func providerText(_ name: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name).font(.callout.weight(.semibold))
            Text(label).font(.subheadline).foregroundStyle(.secondary)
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
                    let added = favorites.add(title: title.displayTitle, service: source, url: url, artwork: title.artwork)
                    notice = CatalogNotice(text: added ? "Saved the exact provider link to your watchlist." : (favorites.lastError ?? "Already in your watchlist."),
                                           isConfirmation: added || favorites.lastError == nil)
                } label: { Image(systemName: favorites.contains(url: url) ? "bookmark.fill" : "bookmark") }
                    .buttonStyle(.borderless)
                    .help("Save this link to your watchlist").accessibilityLabel("Save \(option.service.name) link")
            }
            if let url = option.url, !DeviceDirectory.shared.others.isEmpty {
                Menu {
                    ForEach(DeviceDirectory.shared.others) { device in
                        Button(device.name, systemImage: device.symbol) { sendURL(url, serviceName: option.service.name, to: device) }
                    }
                } label: {
                    Image(systemName: "arrow.up.forward.app")
                }
                .menuStyle(.borderlessButton).fixedSize()
                .help("Play \(option.service.name) link on another device")
                .accessibilityLabel("Play \(option.service.name) link on another device")
            }
            Button(source == nil ? "Open in Browser" : "Open") { store.openDestination(option); dismiss() }.buttonStyle(.borderedProminent)
        }
        .padding(10)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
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
            let result = await CatalogWatchlist.playOn(title, to: device, in: preferred, catalog: catalog, store: store, country: country) { notice = $0 }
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
            Text("This product uses the TMDB API but is not endorsed or certified by TMDB.").font(.subheadline).foregroundStyle(.secondary)
        }
    }
}
