import Foundation
import Observation

struct CatalogTitle: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let media_type: String?
    let title: String?
    let name: String?
    let overview: String?
    let poster_path: String?
    let release_date: String?
    let first_air_date: String?
    var original_language: String? = nil
    var popularity: Double? = nil
    var genre_ids: [Int]? = nil
    var displayTitle: String { title ?? name ?? "Untitled" }
    var kind: String { media_type == "tv" ? "tv" : "movie" }
    var key: String { "\(kind):\(id)" }
    var year: String { String((release_date ?? first_air_date ?? "").prefix(4)) }
    var artwork: URL? { poster_path.flatMap { URL(string: "https://image.tmdb.org/t/p/w342\($0)") } }
    var kindLabel: String { kind == "tv" ? "Series" : "Film" }
    /// Discover endpoints omit `media_type`; record it so detail and availability use the right path.
    func withKind(_ kind: DiscoveryKind) -> CatalogTitle {
        CatalogTitle(id: id, media_type: kind.rawValue, title: title, name: name, overview: overview,
                     poster_path: poster_path, release_date: release_date, first_air_date: first_air_date, original_language: original_language, popularity: popularity, genre_ids: genre_ids)
    }
}

enum DiscoveryKind: String, CaseIterable, Sendable {
    case movie, tv
}

struct CatalogGenre: Decodable, Sendable {
    let id: Int
    let name: String
}

struct GenreShelf: Identifiable {
    let name: String
    let titles: [CatalogTitle]
    var id: String { name }
}

/// A provider entry from the catalog's official per-region watch-provider list.
struct WatchProvider: Codable, Hashable, Sendable {
    let provider_id: Int
    let provider_name: String
}

/// What the Home discovery shelves currently represent. Kept explicit so the UI never implies
/// that popular titles are filtered to the person's services when they are not.
struct DiscoveryScope: Equatable, Sendable {
    /// Enabled sources the catalog lists for the region, in sidebar order.
    var matched: [StreamingService] = []
    /// Enabled sources with no provider entry in the region's list.
    var unmatched: [StreamingService] = []
    /// The single source applied as a filter, if any.
    var filter: StreamingService?
    /// Non-nil when the shelves show unfiltered popular titles, with the honest reason.
    var fallbackReason: String?
    /// True when the fallback came from a failed provider-list request and is worth retrying.
    var retryable = false
    var personalized: Bool { fallbackReason == nil }
}

extension StreamingService {
    /// Matches a provider name from the catalog's official list. Uses the source's own aliases,
    /// plus the same service's ad-supported, kids, premium, or free tiers. Reseller channels
    /// (for example "… Amazon Channel") are a different storefront and never match.
    /// For discovery, the catalog's plain "YouTube" entry is its rent/buy storefront, so only the
    /// Premium and Free tiers count; title details still match it so Find can search YouTube.
    func matchesWatchProvider(_ name: String, forDiscovery: Bool = false) -> Bool {
        let lowered = name.lowercased()
        if forDiscovery && self == .youtube && lowered == "youtube" { return false }
        if matchesCatalogProvider(name) { return plusSignAgrees(with: name) }
        guard !lowered.contains("channel") else { return false }
        for suffix in [" standard with ads", " basic with ads", " with ads", " premium", " kids", " free"] where lowered.hasSuffix(suffix) {
            let base = String(name.dropLast(suffix.count))
            return matchesCatalogProvider(base) && plusSignAgrees(with: base)
        }
        return false
    }

    /// Name normalization drops punctuation, so a custom "Example+" would otherwise equal a
    /// separate "Example" store. Require the matching custom alias to agree on the plus sign.
    private func plusSignAgrees(with name: String) -> Bool {
        guard let definition else { return true }
        func normalized(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        let aliases = ([definition.name] + definition.catalogNames).filter { normalized($0) == normalized(name) }
        return aliases.isEmpty || aliases.contains { $0.contains("+") == name.contains("+") }
    }
}

struct CatalogProvider: Decodable, Identifiable, Sendable {
    let provider_id: Int
    let provider_name: String
    var id: Int { provider_id }
}

struct RegionalAvailability: Decodable, Sendable {
    let link: URL?
    let flatrate: [CatalogProvider]?
    let free: [CatalogProvider]?
    let ads: [CatalogProvider]?
    let rent: [CatalogProvider]?
    let buy: [CatalogProvider]?

    /// Enabled sources that list this title, best access type first.
    func sources(among services: [StreamingService]) -> [(service: StreamingService, label: String)] {
        var seen = Set<StreamingService>()
        var result: [(service: StreamingService, label: String)] = []
        for (label, providers) in [("Subscription", flatrate), ("Free", free), ("With ads", ads), ("Rent", rent), ("Buy", buy)] {
            for provider in providers ?? [] {
                if let service = services.first(where: { $0.matchesWatchProvider(provider.provider_name) }), seen.insert(service).inserted {
                    result.append((service, label))
                }
            }
        }
        return result
    }
}

struct UpcomingEpisode: Identifiable, Sendable {
    let series: CatalogTitle
    let name: String
    let airDate: String
    let season: Int
    let episode: Int
    var id: String { series.key }
}

/// Optional metadata integration. Playback and library search work without an API token.
@MainActor @Observable
final class CatalogStore {
    let destinations: StreamingDestinationsStore
    private let followedStore: FollowedSeriesStore
    private(set) var discoveryFilms: [CatalogTitle] = []
    private(set) var discoverySeries: [CatalogTitle] = []
    @ObservationIgnored private var genreNames: [String: [Int: String]] = [:]

    /// Genre rows from the already filtered discovery pool, so they never spend extra requests.
    /// Each title appears in one place: Top 10 titles stay out of the genre rows, and every other
    /// title joins a single row.
    private(set) var discoveryGenres: [GenreShelf] = []

    /// Movie genres that share a row with the matching series genre.
    private static let sharedGenreNames = [28: "Action & Adventure", 12: "Action & Adventure", 878: "Sci-Fi & Fantasy",
                                           14: "Sci-Fi & Fantasy", 10752: "War & Politics"]

    private func genreShelves() -> [GenreShelf] {
        let featured = Set((discoveryFilms.prefix(10) + discoverySeries.prefix(10)).map(\.key))
        let titles = (discoveryFilms + discoverySeries).filter { !featured.contains($0.key) }.sorted {
            if $0.popularity == $1.popularity { return $0.key < $1.key }
            return ($0.popularity ?? 0) > ($1.popularity ?? 0)
        }
        let genres: [[String]] = titles.map { title in
            var names: [String] = []
            for id in title.genre_ids ?? [] {
                let name = title.kind == "movie" ? Self.sharedGenreNames[id] ?? genreNames["movie"]?[id] : genreNames["tv"]?[id]
                if let name, !names.contains(name) { names.append(name) }
            }
            return names
        }
        var available = Set(genres.joined())
        while true {
            var rows: [String: [CatalogTitle]] = [:]
            for (title, names) in zip(titles, genres) {
                // Most popular first, each into whichever of its genres has the fewest titles so far,
                // so rows fill evenly; ties keep the catalog's first-listed genre.
                guard let name = names.filter(available.contains).min(by: { rows[$0, default: []].count < rows[$1, default: []].count }) else { continue }
                rows[name, default: []].append(title)
            }
            let kept = rows.filter { $0.value.count >= 5 }.sorted {
                $0.value.count == $1.value.count ? $0.key < $1.key : $0.value.count > $1.value.count
            }.prefix(8)
            let keptNames = Set(kept.map(\.key))
            if keptNames == available { return kept.map { GenreShelf(name: $0.key, titles: $0.value) } }
            // Titles from a dropped row move to another of their genres on the next pass.
            available = keptNames
        }
    }

    private(set) var discoveryScope: DiscoveryScope?
    private(set) var discoveryError: String?
    private(set) var discoveryLoading = false
    @ObservationIgnored private var discoveryKey = ""
    @ObservationIgnored private var discoveryID = UUID()
    @ObservationIgnored private var discoveryFetchedAt = Date.distantPast
    @ObservationIgnored private var providerCache = ProviderCache()
    @ObservationIgnored private let providerFile = FavoritesStore.defaultFileURL().deletingLastPathComponent().appendingPathComponent("catalog-providers-v1.json")
    private(set) var resultQuery = ""
    private(set) var results: [CatalogTitle] = []
    private(set) var upcoming: [UpcomingEpisode] = []
    var followed: [CatalogTitle] { followedStore.items }
    private(set) var isLoading = false
    private(set) var error: String?
    /// A personal TMDB token is saved in Settings.
    private(set) var configured = false
    /// Catalog discovery works: through Streamy's relay, or a personal token.
    var available: Bool { StreamyRelay.baseURL != nil || configured }
    private(set) var upcomingError: String?
    @ObservationIgnored private var metadataCache: [String: (date: Date, details: CatalogMetadata)] = [:]
    @ObservationIgnored private var availabilityCache: [String: (date: Date, value: RegionalAvailability?)] = [:]
    @ObservationIgnored private var prefetching: Set<String> = []
    @ObservationIgnored private var searchID = UUID()
    @ObservationIgnored private let session: URLSession

    init(destinations: StreamingDestinationsStore = StreamingDestinationsStore(), followed: FollowedSeriesStore = FollowedSeriesStore()) {
        self.destinations = destinations
        self.followedStore = followed
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.urlCache = URLCache(memoryCapacity: 10_000_000, diskCapacity: 30_000_000)
        session = URLSession(configuration: config)
        configured = readToken() != nil
        if let data = try? Data(contentsOf: providerFile), let stored = try? JSONDecoder().decode(ProviderCache.self, from: data) { providerCache = stored }
    }

    @discardableResult
    func saveToken(_ token: String) -> Bool {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { error = "Enter a TMDB API Read Access Token."; return false }
        guard !value.contains("\n"), !value.contains("\r") else { error = "Enter a valid token."; return false }
        do { try LocalCredentials.set("TMDB_TOKEN", value: value) }
        catch { self.error = "Could not save the token: \(error.localizedDescription)"; return false }
        configured = true; error = nil
        NotificationCenter.default.post(name: Self.credentialsChanged, object: nil)
        return true
    }

    func removeToken() {
        do { try LocalCredentials.set("TMDB_TOKEN", value: nil) }
        catch { self.error = "Could not remove the token: \(error.localizedDescription)"; return }
        searchID = UUID(); configured = false; results = []; upcoming = []; error = nil; isLoading = false
        clearDiscovery()
        metadataCache.removeAll(); availabilityCache.removeAll()
        NotificationCenter.default.post(name: Self.credentialsChanged, object: nil)
    }

    private func readToken() -> String? {
        LocalCredentials.get("TMDB_TOKEN")
    }

    private(set) var hasMoreSearch = false
    @ObservationIgnored private var searchPage = 0

    func search(_ query: String, more: Bool = false) async {
        if more && (query != resultQuery || isLoading || !hasMoreSearch) { return }
        let id = UUID(); searchID = id
        if !more { results = []; resultQuery = query; searchPage = 0; hasMoreSearch = false }
        error = nil
        guard available, query.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 else { isLoading = false; return }
        isLoading = true
        defer { if searchID == id { isLoading = false } }
        do {
            struct Response: Decodable { let results: [CatalogTitle]; let total_pages: Int }
            let page = searchPage + 1
            let response: Response = try await request("search/multi", query: [URLQueryItem(name: "query", value: query), URLQueryItem(name: "include_adult", value: "false"), URLQueryItem(name: "page", value: String(page))])
            try Task.checkCancellation()
            guard searchID == id, available else { return }
            let incoming = response.results.filter { ["movie", "tv"].contains($0.media_type ?? "") }
            var seen = Set(results.map(\.key))
            results += incoming.filter { seen.insert($0.key).inserted }
            searchPage = page
            hasMoreSearch = page < min(response.total_pages, 500)
        } catch is CancellationError { }
        catch { if !Task.isCancelled && searchID == id { self.error = error.localizedDescription } }
    }

    /// Fills the Home film and series shelves. When the region's official provider list includes
    /// the enabled sources, results are restricted to those provider IDs; otherwise the shelves
    /// fall back to popular titles and `discoveryScope.fallbackReason` says why.
    func discover(country: String, sources: [StreamingService], filter: StreamingService?, languages: [String] = ["en", "hi", "mr"], force: Bool = false) async {
        guard available else { clearDiscovery(); return }
        let key = "\(country)|\(sources.map(\.rawValue).joined(separator: ","))|\(filter?.rawValue ?? "")|\(languages.sorted().joined(separator: ","))"
        let hasResults = !discoveryFilms.isEmpty || !discoverySeries.isEmpty
        if !force, genreNames.count == 2, key == discoveryKey, hasResults, Date().timeIntervalSince(discoveryFetchedAt) < 3600 { return }
        if key != discoveryKey { discoveryFilms = []; discoverySeries = []; discoveryGenres = []; discoveryScope = nil }
        let id = UUID(); discoveryID = id
        discoveryLoading = true; discoveryError = nil
        defer { if discoveryID == id { discoveryLoading = false } }

        var scope = DiscoveryScope()
        var providerIDs: [Int] = []
        let region = Locale.current.localizedString(forRegionCode: country) ?? country
        do {
            let providers = try await watchProviders(country: country, force: force)
            var idsBySource: [StreamingService: Set<Int>] = [:]
            for source in sources {
                let ids = Set(providers.filter { source.matchesWatchProvider($0.provider_name, forDiscovery: true) }.map(\.provider_id))
                if ids.isEmpty { scope.unmatched.append(source) } else { scope.matched.append(source); idsBySource[source] = ids }
            }
            if let filter, let ids = idsBySource[filter] {
                scope.filter = filter
                providerIDs = ids.sorted()
            } else {
                providerIDs = idsBySource.values.reduce(into: Set<Int>()) { $0.formUnion($1) }.sorted()
            }
            if providerIDs.isEmpty {
                scope.fallbackReason = sources.isEmpty ? "No sources are enabled, so these are popular titles." : "Your sources aren’t listed for \(region), so these are popular titles."
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            scope.fallbackReason = "Your services couldn’t be matched right now, so these are popular titles."
            scope.retryable = true
        }

        do {
            async let genresLoaded = loadGenreLists()
            async let films = discoverTitles(.movie, country: country, providerIDs: providerIDs, languages: languages)
            async let series = discoverTitles(.tv, country: country, providerIDs: providerIDs, languages: languages)
            let (filmResults, seriesResults, loadedGenres) = try await (films, series, genresLoaded)
            try Task.checkCancellation()
            guard discoveryID == id, available else { return }
            discoveryFilms = filmResults
            discoverySeries = seriesResults
            discoveryGenres = genreShelves()
            discoveryScope = scope
            if !loadedGenres { discoveryError = "Some genre shelves couldn’t load. Try again to refresh them." }
            // An error fallback is not cached, so returning to Home tries to personalize again.
            discoveryKey = scope.retryable ? "" : key
            discoveryFetchedAt = Date()
        } catch {
            if !Task.isCancelled && discoveryID == id { discoveryError = error.localizedDescription }
        }
    }

    /// Official movie and TV genre namespaces differ; keep their ID/name maps separate.
    private func loadGenreLists() async -> Bool {
        if genreNames.count == 2 { return true }
        struct Response: Decodable { let genres: [CatalogGenre] }
        async let films: Response? = try? request("genre/movie/list")
        async let series: Response? = try? request("genre/tv/list")
        let (movieList, tvList) = await (films, series)
        guard !Task.isCancelled else { return false }
        if let movieList { genreNames["movie"] = Dictionary(movieList.genres.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }) }
        if let tvList { genreNames["tv"] = Dictionary(tvList.genres.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first }) }
        return genreNames.count == 2
    }

    private func discoverTitles(_ kind: DiscoveryKind, country: String, providerIDs: [Int], languages: [String]) async throws -> [CatalogTitle] {
        var query = [URLQueryItem(name: "sort_by", value: "popularity.desc"), URLQueryItem(name: "include_adult", value: "false")]
        if providerIDs.isEmpty {
            if kind == .movie { query.append(URLQueryItem(name: "region", value: country)) }
        } else {
            // Pipe means "any of these providers"; restrict to included-with-plan offers, not rentals.
            query += [URLQueryItem(name: "watch_region", value: country),
                      URLQueryItem(name: "with_watch_providers", value: providerIDs.map(String.init).joined(separator: "|")),
                      URLQueryItem(name: "with_watch_monetization_types", value: "flatrate|free|ads")]
        }
        // Daily news and talk shows dominate series popularity without being series people binge.
        if kind == .tv { query.append(URLQueryItem(name: "without_genres", value: "10763,10767")) }
        struct Response: Decodable { let results: [CatalogTitle] }
        // The endpoint accepts one original language per query. Merge the selected languages.
        // Three pages each give the genre rows enough titles that none has to repeat another row;
        // only the first page must load, and pages past the end come back empty.
        let baseQuery = query
        let batches = try await withThrowingTaskGroup(of: [CatalogTitle].self) { group in
            for language in Set(languages) {
                group.addTask {
                    var titles: [CatalogTitle] = []
                    // Fetch pages sequentially per language rather than bursting all 18 requests.
                    for page in 1...3 {
                        try Task.checkCancellation()
                        do {
                            let response: Response = try await self.request("discover/\(kind.rawValue)", query: baseQuery + [
                                URLQueryItem(name: "with_original_language", value: language), URLQueryItem(name: "page", value: String(page))])
                            if response.results.isEmpty { break }
                            titles += response.results
                        } catch {
                            try Task.checkCancellation()
                            if page == 1 { throw error }
                            break
                        }
                    }
                    return titles
                }
            }
            var titles: [CatalogTitle] = []
            for try await batch in group { titles += batch }
            return titles
        }
        var seen = Set<Int>()
        return batches.filter { $0.poster_path != nil && seen.insert($0.id).inserted }
            .sorted { ($0.popularity ?? 0) > ($1.popularity ?? 0) }.map { $0.withKind(kind) }
    }

    /// The region's official provider list (films and series combined), cached for a week on disk.
    /// A stale list is reused if refreshing fails.
    private func watchProviders(country: String, force: Bool) async throws -> [WatchProvider] {
        let cached = providerCache.regions[country]
        if !force, let cached, Date().timeIntervalSince(cached.fetchedAt) < 7 * 86400 { return cached.providers }
        struct Response: Decodable { let results: [WatchProvider] }
        do {
            let region = [URLQueryItem(name: "watch_region", value: country)]
            async let films: Response = request("watch/providers/movie", query: region)
            async let series: Response = request("watch/providers/tv", query: region)
            let (filmList, seriesList) = try await (films, series)
            var seen = Set<Int>()
            let providers = (filmList.results + seriesList.results).filter { seen.insert($0.provider_id).inserted }
            providerCache.regions[country] = ProviderCache.Entry(fetchedAt: Date(), providers: providers)
            if let data = try? JSONEncoder().encode(providerCache) { try? data.write(to: providerFile, options: .atomic) }
            return providers
        } catch {
            try Task.checkCancellation()
            if let cached, !(error is CancellationError) { return cached.providers }
            throw error
        }
    }

    private func clearDiscovery() {
        discoveryID = UUID(); discoveryFilms = []; discoverySeries = []; discoveryGenres = []; discoveryScope = nil
        discoveryKey = ""; discoveryError = nil; discoveryLoading = false
    }

    func metadata(for title: CatalogTitle) async throws -> CatalogMetadata {
        if let cached = metadataCache[title.key], Date().timeIntervalSince(cached.date) < 3600 { return cached.details }
        let credits = title.kind == "tv" ? "aggregate_credits" : "credits"
        let details: CatalogMetadata = try await request("\(title.kind)/\(title.id)", query: [URLQueryItem(name: "append_to_response", value: credits)])
        try Task.checkCancellation()
        if metadataCache.count >= 100, let oldest = metadataCache.min(by: { $0.value.date < $1.value.date })?.key { metadataCache.removeValue(forKey: oldest) }
        metadataCache[title.key] = (Date(), details)
        return details
    }

    func availability(for title: CatalogTitle, country: String) async throws -> RegionalAvailability? {
        if let cached = cachedAvailability(for: title, country: country) { return cached.value }
        struct Response: Decodable { let results: [String: RegionalAvailability] }
        let response: Response = try await request("\(title.kind)/\(title.id)/watch/providers")
        if availabilityCache.count >= 200 { availabilityCache.removeAll() }
        availabilityCache["\(title.key):\(country)"] = (Date(), response.results[country])
        return response.results[country]
    }

    /// Synchronous cache reads so an opened title can draw its details on the first frame.
    func cachedMetadata(for title: CatalogTitle) -> CatalogMetadata? {
        guard let cached = metadataCache[title.key], Date().timeIntervalSince(cached.date) < 3600 else { return nil }
        return cached.details
    }
    func cachedAvailability(for title: CatalogTitle, country: String) -> (value: RegionalAvailability?, date: Date)? {
        guard let cached = availabilityCache["\(title.key):\(country)"], Date().timeIntervalSince(cached.date) < 3600 else { return nil }
        return (cached.value, cached.date)
    }

    /// Warms details and availability while the pointer rests on a title, so opening it feels instant.
    func prefetch(_ title: CatalogTitle, country: String) {
        guard available, prefetching.count < 2, cachedMetadata(for: title) == nil || cachedAvailability(for: title, country: country) == nil,
              prefetching.insert(title.key).inserted else { return }
        Task { [weak self] in
            _ = try? await self?.metadata(for: title)
            _ = try? await self?.availability(for: title, country: country)
            self?.prefetching.remove(title.key)
        }
    }

    func toggleFollow(_ title: CatalogTitle) { error = followedStore.toggle(title) }

    static let credentialsChanged = Notification.Name("StreamyCatalogCredentialsChanged")

    func refreshCredentials() {
        let enabled = readToken() != nil
        error = nil
        guard enabled != configured else { return }
        configured = enabled
        searchID = UUID(); results = []; upcoming = []; isLoading = false
        clearDiscovery(); metadataCache.removeAll(); availabilityCache.removeAll()
    }

    func refreshUpcoming() async {
        guard available else { upcoming = []; return }
        upcomingError = nil
        var episodes: [UpcomingEpisode] = []
        for series in followed {
            if Task.isCancelled { return }
            do {
                struct Episode: Decodable { let name: String; let air_date: String?; let season_number: Int; let episode_number: Int }
                struct Details: Decodable { let next_episode_to_air: Episode? }
                let details: Details = try await request("tv/\(series.id)")
                if let episode = details.next_episode_to_air, let date = episode.air_date {
                    episodes.append(UpcomingEpisode(series: series, name: episode.name, airDate: date, season: episode.season_number, episode: episode.episode_number))
                }
            } catch { if !Task.isCancelled { upcomingError = "Some episode dates could not be refreshed. Dates are not regional streaming release guarantees." } }
        }
        guard !Task.isCancelled, available else { return }
        upcoming = episodes.filter { episode in followed.contains { $0.key == episode.series.key } }.sorted { $0.airDate < $1.airDate }
    }

    private func request<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        try Task.checkCancellation()
        let relay = StreamyRelay.baseURL
        let token = relay == nil ? readToken() : nil
        guard relay != nil || token != nil else { throw CatalogError(message: "Add a TMDB read token in Settings to enable catalog discovery.") }
        var components = URLComponents(string: "\(relay?.absoluteString ?? "https://api.themoviedb.org")/\(relay == nil ? "" : "tmdb/")3/\(path)")
        components?.queryItems = query.isEmpty ? nil : query
        guard let url = components?.url else { throw CatalogError(message: "The catalog URL is invalid.") }
        var request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy)
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        var data = Data()
        var response: URLResponse?
        // A brief server or network hiccup (often the first request after launch) is retried before it is shown.
        for attempt in 0..<3 {
            if attempt > 0 { try await Task.sleep(for: .milliseconds(400 * attempt)) }
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                try Task.checkCancellation()
                let transient: Set<URLError.Code> = [.timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed, .secureConnectionFailed]
                if let error = error as? URLError, transient.contains(error.code), attempt < 2 { continue }
                if let error = error as? URLError, error.code == .timedOut {
                    throw CatalogError(message: "The catalog didn’t respond in time. Check your network, then try again.")
                }
                throw error
            }
            if let status = (response as? HTTPURLResponse)?.statusCode, status >= 500, attempt < 2 { continue }
            break
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw CatalogError(message: status == 401 && relay == nil ? "TMDB rejected the token. Update it in Settings."
                : status == 404 ? "This title isn’t in the catalog." : "Titles couldn’t load right now. Try again in a moment.")
        }
        guard data.count <= 2_000_000 else { throw CatalogError(message: "The catalog response was too large.") }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

private struct ProviderCache: Codable {
    struct Entry: Codable { let fetchedAt: Date; let providers: [WatchProvider] }
    var regions: [String: Entry] = [:]
}

private struct CatalogError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
