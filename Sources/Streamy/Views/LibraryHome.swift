import SwiftUI

struct LibraryHome: View {
    let store: WebViewStore
    let favorites: FavoritesStore
    let catalog: CatalogStore
    /// Hidden when the docked sidebar already lists every source.
    var showsSourceShortcuts = true
    @AppStorage("serviceOrder") private var serviceOrder = ""
    @AppStorage("visibleServices") private var visible = StreamingService.allCases.map(\.rawValue).joined(separator: ",")
    @AppStorage("catalogCountry") private var country = "IN"
    @AppStorage("discoveryFilter") private var discoveryFilter = ""
    @AppStorage("catalogLanguages") private var languageSelection = "en,hi,mr"
    @State private var selectedTitle: CatalogTitle?
    @AppStorage("homeTipsDismissed") private var tipsDismissed = false
    @State private var undoItem: PlaybackItem?
    @State private var expandedShelf: GenreShelf?
    @State private var notice: CatalogNotice?

    private var services: [StreamingService] {
        StreamingService.ordered(serviceOrder).filter { store.services.contains($0) && visible.split(separator: ",").contains(Substring($0.rawValue)) }
    }
    private var continuing: [PlaybackItem] { store.history.continuing }
    /// Prefer a recent title the banner can show well: real artwork and a specific name.
    private var featured: PlaybackItem? {
        continuing.prefix(4).first { $0.artwork != nil && !$0.hasGenericTitle } ?? continuing.first
    }
    private var upNext: [FavoriteItem] { favorites.items.filter { !$0.isWatched }.prefix(12).map { $0 } }
    private var filterService: StreamingService? { services.first { $0.rawValue == discoveryFilter } }
    private var discoveryTask: String {
        "\(country)|\(catalog.configured)|\(services.map(\.rawValue).joined(separator: ","))|\(filterService?.rawValue ?? "")|\(languageSelection)"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Layout.sectionSpacing) {
                header.reveal(0)
                if !tipsDismissed { tips.transition(.opacity.combined(with: .move(edge: .top))) }
                if let featured { ResumeFeature(item: featured, store: store, onRemove: removeFromHistory).reveal(1) }
                if showsSourceShortcuts { sources.reveal(2) }
                if continuing.count > 1 { alsoWatching.reveal(3) }
                if !upNext.isEmpty { watchlist.reveal(4) }
                if catalog.configured { discovery.reveal(5) }
                else if continuing.isEmpty && favorites.items.isEmpty { gettingStarted.reveal(5) }
                if !catalog.upcoming.isEmpty { upcoming.reveal(6) }
                if !catalog.followed.isEmpty { following.reveal(6) }
                if let error = store.history.error {
                    Label(error, systemImage: "exclamationmark.triangle").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: Layout.maxContentWidth, alignment: .leading)
            .padding(.horizontal, Layout.pageInset).padding(.top, Layout.pageTop).padding(.bottom, 36)
            .frame(maxWidth: .infinity)
        }
        .libraryCanvas()
        .overlay(alignment: .bottom) {
            if let item = undoItem {
                HStack(spacing: 12) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                    Text("Removed “\(item.displayTitle)”").font(.callout).lineLimit(1)
                    Button("Undo") { withAnimation(.snappy) { store.history.restore(item); undoItem = nil } }
                        .buttonStyle(.borderedProminent).controlSize(.small)
                        .keyboardShortcut("z", modifiers: .command)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.2), radius: 10, y: 3)
                .padding(.bottom, 20)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .task(id: item.id) {
                    AccessibilityNotification.Announcement("Removed \(item.displayTitle). Press Command Z to undo.").post()
                    try? await Task.sleep(for: .seconds(6))
                    withAnimation(.snappy) { if undoItem?.id == item.id { undoItem = nil } }
                }
            }
        }
        .catalogNotice($notice)
        .task(id: discoveryTask) { await catalog.discover(country: country, sources: services, filter: filterService, languages: CatalogLanguage.selected(languageSelection).map(\.rawValue)) }
        .task(id: "\(catalog.configured):\(catalog.followed.map(\.key).joined(separator: ","))") { await catalog.refreshUpcoming() }
        .task {
            // After Home settles, warm the most-used sources so the first switch feels instant.
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { store.prewarm(services) }
        }
        .sheet(item: $selectedTitle) { CatalogDetail(title: $0, catalog: catalog, store: store, favorites: favorites) }
        .sheet(item: $expandedShelf) { shelf in
            ShelfGrid(shelf: shelf, catalog: catalog, store: store, favorites: favorites)
        }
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
                    Text("⌘K").font(.callout.monospaced()).foregroundStyle(.secondary)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 12).frame(width: 320, height: 34)
                .background(.quaternary.opacity(0.5), in: Capsule())
                .overlay(Capsule().strokeBorder(.primary.opacity(0.06)))
                .hoverHighlight()
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Search")
        }
    }

    private func removeFromHistory(_ item: PlaybackItem) {
        withAnimation(.snappy) {
            store.history.remove(item)
            undoItem = item
        }
    }

    /// First-run guide to the shortcuts that matter most; dismissed for good with one click.
    private var tips: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "keyboard").font(.title2).foregroundStyle(Color.accentColor).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text("Get Around Faster").font(.headline)
                // Narrow windows get a single compact line, so the tips never push browsing down.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 16) { tipItems }
                    HStack(spacing: 16) { tip("⌘K", "Search"); tip("⇧⌘F", "Viewing mode"); tip("⌘/", "All shortcuts") }
                    HStack(spacing: 16) { tip("⌘K", "Search"); tip("⌘/", "Shortcuts") }
                }
            }
            Spacer(minLength: 8)
            Button("All Shortcuts") { store.showsShortcuts = true }
            Button { withAnimation(.snappy) { tipsDismissed = true } } label: { Image(systemName: "xmark").font(.callout.weight(.semibold)) }
                .buttonStyle(.borderless).help("Hide tips").accessibilityLabel("Hide tips")
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.accentColor.opacity(0.18)))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var tipItems: some View {
        tip("⌘K", "Search everything")
        tip("⌘1–⌘7", "Switch source")
        tip("⇧⌘F", "Viewing mode")
        tip("⌘S", "Sidebar")
        tip("Right-click", "Video options")
    }

    private func tip(_ keys: String, _ label: String) -> some View {
        HStack(spacing: 6) {
            Text(keys).font(.callout.monospaced().weight(.semibold))
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(.quaternary.opacity(0.7), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            Text(label).font(.callout).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var sources: some View {
        Shelf(spacing: 8) {
            ForEach(services) { service in
                Button { store.select(service) } label: { SourceChip(service: service) }
                    .buttonStyle(PressableButtonStyle(scale: 0.96))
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
            SectionHeader("Also in Progress")
            Shelf {
                ForEach(continuing.filter { $0.id != featured?.id }.prefix(10)) { item in
                    CardButton { store.resume(item) } label: {
                        WideCard(title: item.displayTitle, subtitle: [item.displaySubtitle ?? item.service.displayName, item.remainingMinutes].joined(separator: " · "),
                                 artwork: item.artwork, service: item.service, progress: item.progress)
                    }
                    .contextMenu { Button("Remove from Continue Watching", role: .destructive) { removeFromHistory(item) } }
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
                    CardButton { store.open(item.url, in: item.service) } label: {
                        WideCard(title: item.title, subtitle: item.service.displayName, artwork: item.artwork ?? entry?.artwork,
                                 service: item.service, progress: entry.flatMap { $0.completed ? nil : $0.progress })
                    }
                    .contextMenu {
                        Button("Mark as Watched", systemImage: "checkmark.circle") { withAnimation(.snappy) { favorites.setWatched(true, id: item.id) } }
                        Divider()
                        Button("Remove from Watchlist", systemImage: "trash", role: .destructive) { withAnimation(.snappy) { favorites.remove(id: item.id) } }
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
            SectionHeader(title: personalized ? "Popular on Your Services" : "Popular Now") {
                if catalog.discoveryLoading { ProgressView().controlSize(.small).accessibilityLabel("Loading") }
                HeaderAction(title: "Search All Titles") { store.showSearch() }
            }
            HStack(spacing: 12) {
                Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary).accessibilityHidden(true)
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
                Spacer(minLength: 0)
                CatalogLanguageFilter(selection: $languageSelection)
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
                rankedShelf("Top 10 Films", catalog.discoveryFilms)
                rankedShelf("Top 10 Series", catalog.discoverySeries)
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
                else { Text(note).font(.subheadline).foregroundStyle(.secondary) }
            }
        }
    }

    private func retryNote(_ text: String) -> some View {
        HStack(spacing: 8) {
            Text(text).font(.subheadline).foregroundStyle(.secondary)
            Button("Try Again") { Task { await catalog.discover(country: country, sources: services, filter: filterService, languages: CatalogLanguage.selected(languageSelection).map(\.rawValue), force: true) } }
                .buttonStyle(.borderless).font(.subheadline)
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
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if titles.count > 6 {
                        HeaderAction(title: "See All \(titles.count)") { expandedShelf = GenreShelf(name: title, titles: titles) }
                    }
                }
                Shelf {
                    ForEach(titles, id: \.key) { title in
                        CardButton(action: { selectedTitle = title }, onDwell: { catalog.prefetch(title, country: country) })  { CatalogPoster(title: title, showsKind: showsKind) }
                            .catalogTitleMenu(title, catalog: catalog, store: store, favorites: favorites, country: country, notice: $notice) { selectedTitle = title }
                    }
                }
            }
        }
    }

    /// The ten most popular titles with large rank numerals, giving the first shelves a distinct rhythm.
    @ViewBuilder private func rankedShelf(_ title: String, _ titles: [CatalogTitle]) -> some View {
        if !titles.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    if titles.count > 10 {
                        HeaderAction(title: "Browse All \(titles.count)") {
                            expandedShelf = GenreShelf(name: title.replacingOccurrences(of: "Top 10 ", with: "Popular "), titles: titles)
                        }
                    }
                }
                Shelf(spacing: 10) {
                    ForEach(Array(titles.prefix(10).enumerated()), id: \.element.key) { index, title in
                        CardButton(action: { selectedTitle = title }, onDwell: { catalog.prefetch(title, country: country) }) {
                            HStack(alignment: .bottom, spacing: -14) {
                                Text("\(index + 1)")
                                    .font(.system(size: 120, weight: .heavy, design: .rounded))
                                    .foregroundStyle(LinearGradient(colors: [.primary.opacity(0.34), .primary.opacity(0.06)], startPoint: .top, endPoint: .bottom))
                                    // A hairline rim lifts the numeral off the canvas, like embossed signage.
                                    .overlay {
                                        LinearGradient(colors: [.white.opacity(0.3), .clear], startPoint: .top, endPoint: .center)
                                            .mask { Text("\(index + 1)").font(.system(size: 120, weight: .heavy, design: .rounded)) }
                                            .offset(y: -1.5)
                                    }
                                    .frame(minWidth: 56)
                                    .offset(y: 30)
                                    .accessibilityHidden(true)
                                CatalogPoster(title: title)
                            }
                            .accessibilityLabel("Number \(index + 1), \(title.displayTitle), \(title.year)")
                        }
                        .catalogTitleMenu(title, catalog: catalog, store: store, favorites: favorites, country: country, notice: $notice) { selectedTitle = title }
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
                                Text("S\(episode.season), E\(episode.episode) · \(episode.name)").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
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
            Text("Regional streaming availability may differ from the air date.").font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private var following: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader("Series You Follow")
            Shelf {
                ForEach(catalog.followed) { title in
                    CardButton(action: { selectedTitle = title }, onDwell: { catalog.prefetch(title, country: country) })  { CatalogPoster(title: title) }
                        .catalogTitleMenu(title, catalog: catalog, store: store, favorites: favorites, country: country, notice: $notice) {
                            selectedTitle = title
                        } extra: {
                            Button("Unfollow") { catalog.toggleFollow(title) }
                        }
                }
            }
            if let error = catalog.upcomingError { Text(error).font(.subheadline).foregroundStyle(.secondary) }
        }
    }
}

/// The most recent unfinished title as a cinematic banner. Clicking anywhere resumes it.
private struct ResumeFeature: View {
    let item: PlaybackItem
    let store: WebViewStore
    let onRemove: (PlaybackItem) -> Void
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var detail: String {
        [item.displaySubtitle, item.service.displayName, item.remainingMinutes].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        ZStack(alignment: .leading) {
            // A blurred wash of the artwork fills the banner; the artwork itself keeps its 16:9 shape on the right.
            Color.black
                .overlay { ContentArtwork(url: item.artwork, service: item.service).blur(radius: 40).opacity(0.55) }
                .clipped()
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                Color.clear
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay { ContentArtwork(url: item.artwork, service: item.service).scaleEffect(hovering && !reduceMotion ? 1.03 : 1) }
                    .clipped()
                    .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.35)], startPoint: .leading, endPoint: .trailing))
            }
            LinearGradient(stops: [.init(color: .black.opacity(0.85), location: 0), .init(color: .black.opacity(0.4), location: 0.5), .init(color: .clear, location: 0.8)],
                           startPoint: .leading, endPoint: .trailing)
            VStack(alignment: .leading, spacing: 10) {
                Text("CONTINUE WATCHING").font(.caption.weight(.bold)).tracking(1.2).foregroundStyle(.white.opacity(0.8))
                Text(item.displayTitle).font(.system(size: 30, weight: .bold)).foregroundStyle(.white)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 7) {
                    ServiceBadge(service: item.service, size: 18)
                    Text(detail).font(.callout.weight(.medium)).foregroundStyle(.white.opacity(0.9)).lineLimit(1)
                }
                ProgressLine(value: item.progress, track: .white.opacity(0.25)).frame(maxWidth: 320)
                HStack(spacing: 10) {
                    Button { store.resume(item) } label: {
                        Label("Resume", systemImage: "play.fill").font(.body.weight(.semibold))
                            .padding(.horizontal, 18).padding(.vertical, 8)
                            .foregroundStyle(.black)
                            .background(.white, in: Capsule())
                    }
                    .buttonStyle(PressableButtonStyle(scale: 0.96))
                    .keyboardShortcut(.defaultAction)
                    Menu {
                        Button("Remove from Continue Watching", systemImage: "xmark", role: .destructive) { onRemove(item) }
                    } label: {
                        Image(systemName: "ellipsis").font(.body.weight(.semibold)).foregroundStyle(.white)
                            .frame(width: 34, height: 34).background(.white.opacity(0.18), in: Circle())
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Title options")
                }
                .padding(.top, 4)
            }
            .padding(28)
            .frame(maxWidth: 520, alignment: .leading)
        }
        // Shorter windows keep the discovery rows within reach.
        .containerRelativeFrame(.vertical) { height, _ in min(280, max(190, height * 0.3)) }
        .clipShape(.rect(cornerRadius: 16, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.white.opacity(0.08)) }
        .shadow(color: .black.opacity(0.25), radius: 14, y: 6)
        // Ambient backlight: the artwork's own colors spill onto the canvas behind the banner.
        .background {
            // Sized to the banner first, otherwise the fill-scaled image would blur across the whole page.
            Color.clear
                .overlay { ContentArtwork(url: item.artwork, service: item.service) }
                .clipped()
                .blur(radius: 44)
                .opacity(hovering ? 0.55 : 0.4)
                .scaleEffect(x: 0.96, y: 1.1)
                .offset(y: 22)
                .allowsHitTesting(false)
        }
        .contentShape(.rect(cornerRadius: 16))
        .onTapGesture { store.resume(item) }
        .onHover { value in withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { hovering = value } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Continue watching \(item.displayTitle)")
        .accessibilityHint("\(item.service.displayName), \(item.remainingMinutes). Press Return to resume.")
    }
}

extension PlaybackItem {
    /// The show or film name, without provider boilerplate. Falls back to the page address when the
    /// provider only exposed a generic site title.
    var displayTitle: String { parsedTitle.title }
    /// Episode or chapter detail when the provider exposes one ("The Nexus Event", "Episode 771").
    var displaySubtitle: String? { parsedTitle.detail }
    var remainingMinutes: String {
        let minutes = max(1, Int(ceil((duration - position) / 60)))
        return minutes >= 60 ? "\(minutes / 60) hr \(minutes % 60) min left" : "\(minutes) min left"
    }

    var hasGenericTitle: Bool { Self.isGeneric(title, service: service) }

    static func isGeneric(_ title: String, service: StreamingService) -> Bool {
        let value = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let name = service.displayName.lowercased()
        return value.isEmpty || value == name || value.hasPrefix("\(name) - watch") || value.hasPrefix("\(name) | watch")
            || value.contains("watch tv shows, movies") || value == "home - \(name)" || value == "\(name) - home"
    }

    private var parsedTitle: (title: String, detail: String?) {
        if hasGenericTitle { return titleFromAddress ?? ("Continue on \(service.displayName)", nil) }
        var value = title
        if value.lowercased().hasPrefix("watch ") { value = String(value.dropFirst(6)) }
        for suffix in [" on \(service.displayName)", " - \(service.displayName)", " | \(service.displayName)"] {
            if value.range(of: suffix, options: [.caseInsensitive, .anchored, .backwards]) != nil { value = String(value.dropLast(suffix.count)) }
        }
        // "… Episode no. 771 TV Series Online - SonyLIV" → "…" + "Episode 771"
        for marker in [" TV Series Online", " Online on ", " Full Episode Online", " Online"] {
            if let range = value.range(of: marker, options: .caseInsensitive) { value = String(value[..<range.lowerBound]) }
        }
        // Trailing hashtags ("… #ballondor #harrykane") are search tags, not part of the name.
        if let range = value.range(of: #"(\s+#[^\s#]+)+\s*$"#, options: .regularExpression), range.lowerBound > value.startIndex {
            value = String(value[..<range.lowerBound])
        }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = value.range(of: #"\s+Episode(\s+no\.?)?\s+(\d+)$"#, options: [.regularExpression, .caseInsensitive]) {
            let number = value[range].split(separator: " ").last.map(String.init) ?? ""
            return (String(value[..<range.lowerBound]), "Episode \(number)")
        }
        if let range = value.range(of: " · ") {
            return (String(value[..<range.lowerBound]), String(value[range.upperBound...]))
        }
        return (value, nil)
    }

    /// Hotstar-style paths: /in/shows/loki/123/the-nexus-event/456/watch → "Loki", "The Nexus Event".
    private var titleFromAddress: (title: String, detail: String?)? {
        let parts = url.pathComponents.filter { $0 != "/" && !$0.allSatisfy(\.isNumber) && $0.count > 2 }
        guard let kind = parts.firstIndex(where: { ["shows", "movies", "tv", "show", "movie", "sports"].contains($0) }) else { return nil }
        let slugs = parts[(kind + 1)...].filter { !["watch", "episode", "season"].contains($0) }
        guard let first = slugs.first else { return nil }
        func words(_ slug: String) -> String { slug.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ") }
        return (words(first), slugs.dropFirst().first.map(words))
    }
}

extension PlaybackHistory {
    /// The playback record for a saved page, matched with the same URL normalization history uses.
    func entry(for item: FavoriteItem) -> PlaybackItem? {
        let url = Self.normalizedURL(item.url, service: item.service)
        return items.first { $0.service == item.service && $0.url == url }
    }
}

/// Every title in a shelf as a grid, so a long row can be scanned at once.
private struct ShelfGrid: View {
    let shelf: GenreShelf
    let catalog: CatalogStore
    let store: WebViewStore
    let favorites: FavoritesStore
    @AppStorage("catalogCountry") private var country = "IN"
    @State private var selected: CatalogTitle?
    @State private var notice: CatalogNotice?
    @Environment(\.dismiss) private var dismiss
    @State private var size: CGSize = {
        let window = (NSApp.keyWindow ?? NSApp.mainWindow)?.frame.size ?? CGSize(width: 1280, height: 860)
        return CGSize(width: max(560, min(980, window.width - 60)), height: max(460, min(820, window.height - 70)))
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(shelf.name).font(.title2.bold()).accessibilityAddTraits(.isHeader)
                Text("\(shelf.titles.count) titles").foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(24)
            Divider()
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Layout.poster.width, maximum: Layout.poster.width + 20), spacing: 18, alignment: .top)],
                          alignment: .leading, spacing: 22) {
                    ForEach(shelf.titles, id: \.key) { title in
                        CardButton(action: { selected = title }, onDwell: { catalog.prefetch(title, country: country) }) {
                            CatalogPoster(title: title, showsKind: true)
                        }
                        .catalogTitleMenu(title, catalog: catalog, store: store, favorites: favorites, country: country, notice: $notice) { selected = title }
                    }
                }
                .padding(24)
            }
        }
        .catalogNotice($notice)
        .frame(width: size.width, height: size.height)
        .sheet(item: $selected) { CatalogDetail(title: $0, catalog: catalog, store: store, favorites: favorites) }
    }
}
