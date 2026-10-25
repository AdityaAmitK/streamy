import Foundation
import Observation
import Security

struct StreamingDestination: Codable, Identifiable, Sendable {
    struct Service: Codable, Sendable { let id: String; let name: String }
    struct Addon: Codable, Sendable { let id: String; let name: String }
    struct Price: Codable, Sendable { let formatted: String }
    let service: Service
    let type: String
    let link: String
    let quality: String?
    let addon: Addon?
    let price: Price?
    let expiresOn: Double?
    var id: String { [service.id, type, link, addon?.id ?? "", quality ?? "", price?.formatted ?? ""].joined(separator: "|") }
    /// Preserve the API's link; never synthesize a title or playback URL.
    var url: URL? {
        guard let url = URL(string: link), url.scheme == "https", url.host != nil, url.user == nil, url.password == nil else { return nil }
        return url
    }
    var description: String {
        let label: String
        switch type {
        case "subscription": label = "Subscription"
        case "free": label = "Free"
        case "rent": label = "Rent"
        case "buy": label = "Buy"
        case "addon": label = "Add-on: \(addon?.name ?? "Separate subscription")"
        default: label = type.capitalized
        }
        return [label, price?.formatted, quality?.uppercased()].compactMap { $0 }.joined(separator: " · ")
    }
}

struct DestinationResult: Sendable {
    let options: [StreamingDestination]
    let fetchedAt: Date
    let stale: Bool
    let note: String?
}

/// Paid availability lookups are called only from an opened title's detail view.
/// Owns the request lifetime so closing/reopening a sheet cannot duplicate a charged request.
@MainActor @Observable
final class StreamingDestinationsStore {
    private struct Show: Decodable { let tmdbId: String; let streamingOptions: [String: [StreamingDestination]] }
    private struct Entry: Codable, Sendable {
        let fetchedAt: Date
        let notFound: Bool
        let countries: [String: [StreamingDestination]]
        var fresh: Bool { Date().timeIntervalSince(fetchedAt) < (notFound ? 86400 : 7 * 86400) }
    }
    private struct State: Codable {
        var entries: [String: Entry] = [:]
        var period = ""
        var attempts = 0
        var blockedUntil: Date?
        var keyRejected = false
    }
    private(set) var configured = false
    private(set) var settingsError: String?
    private(set) var revision = 0
    private(set) var attempts = 0
    private(set) var cachedTitles = 0
    @ObservationIgnored private var state = State()
    @ObservationIgnored private var requests: [String: Task<Entry, Error>] = [:]
    @ObservationIgnored private var failures: [String: (date: Date, message: String)] = [:]
    @ObservationIgnored private var credentialGeneration = 0
    @ObservationIgnored private var storageAvailable = true
    @ObservationIgnored private let file: URL
    @ObservationIgnored private let session: URLSession
    private let keychainService = "Streamy.MovieOfTheNight"
    private let keychainAccount = "api-key"

    init() {
        file = FavoritesStore.defaultFileURL().deletingLastPathComponent().appendingPathComponent("streaming-destinations-v1.json")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 25
        session = URLSession(configuration: config, delegate: DestinationRequestDelegate(), delegateQueue: nil)
        if FileManager.default.fileExists(atPath: file.path) {
            do { state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file)) }
            catch { storageAvailable = false; settingsError = "The destination cache could not be read. Restore or remove streaming-destinations-v1.json before making paid requests." }
        }
        configured = readKey() != nil
        refreshPeriod()
        cachedTitles = state.entries.count
    }

    var monthlyCap: Int { min(1000, max(1, UserDefaults.standard.object(forKey: "destinationMonthlyCap") as? Int ?? 900)) }
    var usageLabel: String {
        state.period == Self.period ? "\(attempts) / \(monthlyCap) local attempts this calendar month" : "0 / \(monthlyCap) local attempts this calendar month"
    }
    private static var period: String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let date = calendar.dateComponents([.year, .month], from: Date())
        return "\(date.year ?? 0)-\(date.month ?? 0)"
    }
    private func refreshPeriod() {
        if state.period != Self.period { state.period = Self.period; state.attempts = 0 }
        attempts = state.attempts
    }

    @discardableResult func saveKey(_ key: String) -> Bool {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, !value.contains("\n"), !value.contains("\r") else { settingsError = "Enter a valid developer-portal API key."; return false }
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService, kSecAttrAccount as String: keychainAccount]
        let data = Data(value.utf8)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlocked
            status = SecItemAdd(item as CFDictionary, nil)
        }
        guard status == errSecSuccess else { settingsError = "Keychain could not save the key (\(status))."; return false }
        credentialGeneration += 1; configured = true; state.keyRejected = false; state.blockedUntil = nil
        failures.removeAll(); revision += 1
        do { try persist(); settingsError = nil } catch { settingsError = error.localizedDescription }
        return true
    }
    func removeKey() {
        let status = SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService, kSecAttrAccount as String: keychainAccount] as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { settingsError = "Keychain could not remove the key (\(status))."; return }
        credentialGeneration += 1; configured = false; revision += 1
        // Retain cached links and usage; removing/replacing a key must not reset the request budget.
    }
    private func readKey() -> String? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService, kSecAttrAccount as String: keychainAccount, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne] as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func hasCached(_ title: CatalogTitle) -> Bool { state.entries["\(title.kind)/\(title.id)"] != nil }

    /// Read-only cache access for title browsing. Never starts or refreshes a request.
    func cachedResult(_ title: CatalogTitle, country: String) -> DestinationResult? {
        state.entries["\(title.kind)/\(title.id)"].map { result($0, country: country) }
    }

    func lookup(_ title: CatalogTitle, country: String, refresh: Bool = false) async throws -> DestinationResult {
        let key = "\(title.kind)/\(title.id)"
        let cached = state.entries[key]
        if !refresh, let cached, cached.fresh { return result(cached, country: country) }
        if let request = requests[key] {
            do { return result(try await request.value, country: country) }
            catch { return try fallback(cached, country: country, error: error) }
        }
        if let failure = failures[key], Date().timeIntervalSince(failure.date) < 60 {
            return try fallback(cached, country: country, error: DestinationError(message: failure.message))
        }
        let request = Task { try await fetch(key) }
        requests[key] = request
        defer { requests[key] = nil }
        do {
            let entry = try await request.value
            state.entries[key] = entry
            while state.entries.count > 500, let oldest = state.entries.min(by: { $0.value.fetchedAt < $1.value.fetchedAt })?.key { state.entries.removeValue(forKey: oldest) }
            cachedTitles = state.entries.count
            do { try persist() } catch { settingsError = "Destinations are available, but the cache could not be saved. New requests are paused until storage works."; storageAvailable = false }
            return result(entry, country: country)
        } catch {
            failures[key] = (Date(), error.localizedDescription)
            return try fallback(cached, country: country, error: error)
        }
    }
    private func result(_ entry: Entry, country: String, note: String? = nil) -> DestinationResult {
        var ids = Set<String>()
        let options = (entry.countries[country.lowercased()] ?? []).filter {
            $0.url != nil && ($0.expiresOn == nil || ($0.expiresOn ?? 0) > Date().timeIntervalSince1970) && ids.insert($0.id).inserted
        }
        return DestinationResult(options: options, fetchedAt: entry.fetchedAt, stale: !entry.fresh, note: note)
    }
    private func fallback(_ cached: Entry?, country: String, error: Error) throws -> DestinationResult {
        if let cached { return result(cached, country: country, note: error.localizedDescription) }
        throw error
    }

    private func fetch(_ id: String) async throws -> Entry {
        guard storageAvailable else { throw DestinationError(message: "Paid requests are paused because the local cache or usage file is unavailable.") }
        guard configured, let key = readKey() else { throw DestinationError(message: "Add your Movie of the Night developer-portal key in Settings for exact provider links.") }
        guard !state.keyRejected else { throw DestinationError(message: "The API rejected the key. Replace it in Settings before trying again.") }
        if let blocked = state.blockedUntil, blocked > Date() { throw DestinationError(message: "The API rate limit was reached. New lookups are paused; cached links still work.") }
        refreshPeriod()
        guard state.attempts < monthlyCap else { throw DestinationError(message: "The local monthly request cap has been reached. Cached links still work.") }
        guard let escaped = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let url = URL(string: "https://api.movieofthenight.com/v4/shows/\(escaped)?series_granularity=show") else { throw DestinationError(message: "Invalid title identifier.") }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue(key, forHTTPHeaderField: "X-API-Key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        // Reserve and persist every attempt before sending, including failures and timeouts.
        state.attempts += 1; attempts = state.attempts
        do { try persist() } catch { state.attempts -= 1; attempts = state.attempts; throw DestinationError(message: "Could not save request usage. No API request was sent.") }
        let generation = credentialGeneration
        let (data, response) = try await session.data(for: request)
        guard generation == credentialGeneration else { throw DestinationError(message: "The API key changed during this lookup. Reopen the title to use the current key.") }
        guard let http = response as? HTTPURLResponse else { throw DestinationError(message: "The destination API returned an invalid response.") }
        switch http.statusCode {
        case 200: break
        case 404: return Entry(fetchedAt: Date(), notFound: true, countries: [:])
        case 401, 403:
            state.keyRejected = true; try? persist()
            throw DestinationError(message: "The API rejected the key or its permissions. Check the developer-portal subscription and update the key in Settings.")
        case 429:
            let seconds = Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 86400
            state.blockedUntil = Date().addingTimeInterval(max(60, seconds)); try? persist()
            throw DestinationError(message: "The API rate limit was reached. New lookups are paused; cached links still work.")
        default: throw DestinationError(message: "Destination lookup failed (HTTP \(http.statusCode)). No automatic retry was made.")
        }
        guard data.count <= 4_000_000 else { throw DestinationError(message: "The destination response was too large.") }
        let show: Show
        do { show = try JSONDecoder().decode(Show.self, from: data) }
        catch { throw DestinationError(message: "The destination API response format was not recognized.") }
        guard show.tmdbId == id || show.tmdbId == id.split(separator: "/").last.map(String.init) else { throw DestinationError(message: "The returned title does not match the selected TMDB title.") }
        return Entry(fetchedAt: Date(), notFound: false, countries: show.streamingOptions)
    }
    private func persist() throws {
        guard storageAvailable else { throw DestinationError(message: "Destination storage is unavailable.") }
        try JSONEncoder().encode(state).write(to: file, options: .atomic)
    }
}

private struct DestinationError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Never forward the API credential to another host or spend a second request on a redirect.
private final class DestinationRequestDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
