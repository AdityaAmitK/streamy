import Foundation
import Observation
import Security

struct CatalogTitle: Codable, Identifiable, Hashable, Sendable {
    let id: Int
    let media_type: String?
    let title: String?
    let name: String?
    let overview: String?
    let poster_path: String?
    let release_date: String?
    let first_air_date: String?
    var displayTitle: String { title ?? name ?? "Untitled" }
    var kind: String { media_type == "tv" ? "tv" : "movie" }
    var key: String { "\(kind):\(id)" }
    var year: String { String((release_date ?? first_air_date ?? "").prefix(4)) }
    var artwork: URL? { poster_path.flatMap { URL(string: "https://image.tmdb.org/t/p/w342\($0)") } }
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
    let destinations = StreamingDestinationsStore()
    private(set) var discovery: [CatalogTitle] = []
    private(set) var discoveryError: String?
    private(set) var discoveryLoading = false
    @ObservationIgnored private var discoveryCountry = ""
    @ObservationIgnored private var discoveryFetchedAt = Date.distantPast
    private(set) var resultQuery = ""
    private(set) var results: [CatalogTitle] = []
    private(set) var upcoming: [UpcomingEpisode] = []
    private(set) var followed: [CatalogTitle] = []
    private(set) var isLoading = false
    private(set) var error: String?
    private(set) var configured = false
    private(set) var upcomingError: String?
    @ObservationIgnored private var searchID = UUID()
    @ObservationIgnored private let file = FavoritesStore.defaultFileURL().deletingLastPathComponent().appendingPathComponent("followed-series.json")
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let keychainService = "Streamy.TMDB"
    @ObservationIgnored private let keychainAccount = "read-access-token"

    init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.urlCache = URLCache(memoryCapacity: 10_000_000, diskCapacity: 30_000_000)
        session = URLSession(configuration: config)
        configured = readToken() != nil
        if let data = try? Data(contentsOf: file), let stored = try? JSONDecoder().decode([CatalogTitle].self, from: data) { followed = stored }
    }

    @discardableResult
    func saveToken(_ token: String) -> Bool {
        let value = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { error = "Enter a TMDB API Read Access Token."; return false }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                    kSecAttrService as String: keychainService, kSecAttrAccount as String: keychainAccount]
        let data = Data(value.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        let finalStatus: OSStatus
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            finalStatus = SecItemAdd(item as CFDictionary, nil)
        } else { finalStatus = status }
        guard finalStatus == errSecSuccess else { error = "Keychain could not save the token (\(finalStatus))."; return false }
        configured = true; error = nil
        return true
    }

    func removeToken() {
        let status = SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                                   kSecAttrService as String: keychainService, kSecAttrAccount as String: keychainAccount] as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { error = "Keychain could not remove the token (\(status))."; return }
        searchID = UUID(); configured = false; results = []; discovery = []; discoveryCountry = ""; upcoming = []; error = nil; isLoading = false
    }

    private func readToken() -> String? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass as String: kSecClassGenericPassword,
                                         kSecAttrService as String: keychainService, kSecAttrAccount as String: keychainAccount,
                                         kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne] as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func search(_ query: String) async {
        let id = UUID(); searchID = id
        results = []; resultQuery = query; error = nil
        guard configured, query.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2 else { isLoading = false; return }
        isLoading = true
        defer { if searchID == id { isLoading = false } }
        do {
            struct Response: Decodable { let results: [CatalogTitle] }
            let response: Response = try await request("search/multi", query: [URLQueryItem(name: "query", value: query), URLQueryItem(name: "include_adult", value: "false")])
            try Task.checkCancellation()
            guard searchID == id, configured else { return }
            results = response.results.filter { ["movie", "tv"].contains($0.media_type ?? "") }
        } catch is CancellationError { }
        catch { if !Task.isCancelled && searchID == id { self.error = error.localizedDescription } }
    }

    func discover(country: String, force: Bool = false) async {
        guard configured else { discovery = []; return }
        if !force, discoveryCountry == country, !discovery.isEmpty, Date().timeIntervalSince(discoveryFetchedAt) < 3600 { return }
        discoveryLoading = true; discoveryError = nil
        defer { discoveryLoading = false }
        do {
            struct Response: Decodable { let results: [CatalogTitle] }
            let response: Response = try await request("discover/movie", query: [URLQueryItem(name: "region", value: country), URLQueryItem(name: "sort_by", value: "popularity.desc"), URLQueryItem(name: "include_adult", value: "false")])
            try Task.checkCancellation()
            guard configured else { return }
            discovery = response.results
            discoveryCountry = country
            discoveryFetchedAt = Date()
        } catch { if !Task.isCancelled { discoveryError = error.localizedDescription } }
    }

    func availability(for title: CatalogTitle, country: String) async throws -> RegionalAvailability? {
        struct Response: Decodable { let results: [String: RegionalAvailability] }
        let response: Response = try await request("\(title.kind)/\(title.id)/watch/providers")
        return response.results[country]
    }

    func toggleFollow(_ title: CatalogTitle) {
        if followed.contains(where: { $0.key == title.key }) { followed.removeAll { $0.key == title.key } }
        else if followed.count < 20 { followed.append(title) }
        else { error = "You can follow up to 20 series."; return }
        do { try JSONEncoder().encode(followed).write(to: file, options: .atomic) }
        catch { self.error = "Followed series could not be saved." }
    }

    func refreshUpcoming() async {
        guard configured else { upcoming = []; return }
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
        guard !Task.isCancelled, configured else { return }
        upcoming = episodes.filter { episode in followed.contains { $0.key == episode.series.key } }.sorted { $0.airDate < $1.airDate }
    }

    private func request<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        guard let token = readToken() else { throw CatalogError(message: "Add a TMDB read token in Settings to enable catalog discovery.") }
        var components = URLComponents(string: "https://api.themoviedb.org/3/\(path)")
        components?.queryItems = query
        guard let url = components?.url else { throw CatalogError(message: "The catalog URL is invalid.") }
        var request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw CatalogError(message: status == 401 ? "TMDB rejected the token. Update it in Settings." : "Catalog request failed (\(status)). Try again later.")
        }
        guard data.count <= 2_000_000 else { throw CatalogError(message: "The catalog response was too large.") }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

private struct CatalogError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
