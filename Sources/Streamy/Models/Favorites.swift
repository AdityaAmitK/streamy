import Foundation
import Observation

struct RecentPage: Identifiable, Codable, Hashable, Sendable {
    var id: String { url.absoluteString }
    var service: StreamingService
    var title: String
    var url: URL
    var date: Date
}

@MainActor
@Observable
final class RecentsStore {
    private(set) var items: [RecentPage] = []
    @ObservationIgnored private let fileURL: URL

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? FavoritesStore.defaultFileURL().deletingLastPathComponent().appendingPathComponent("recents.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: self.fileURL), let decoded = try? decoder.decode([RecentPage].self, from: data) {
            items = decoded
        }
    }

    func record(service: StreamingService, title: String, url: URL) {
        guard let host = url.host, service.owns(host: host), !isRoot(url, for: service) else { return }
        let clean = Self.cleanTitle(title, service: service)
        guard !clean.isEmpty, clean != service.displayName else { return }
        items.removeAll { $0.url.absoluteString == url.absoluteString }
        items.insert(RecentPage(service: service, title: clean, url: url, date: Date()), at: 0)
        items = Array(items.prefix(12))
        save()
    }

    func remove(_ page: RecentPage) { items.removeAll { $0.id == page.id }; save() }

    private func isRoot(_ url: URL, for service: StreamingService) -> Bool {
        guard let root = URLComponents(url: service.homeURL, resolvingAgainstBaseURL: false),
              let current = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return root.host == current.host && root.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == current.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    private static func cleanTitle(_ title: String, service: StreamingService) -> String {
        var result = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffixes = [" - YouTube", " | Netflix", " - Netflix", " | Prime Video", " - Prime Video", " | SonyLIV", " - SonyLIV", " | ZEE5", " - ZEE5", " | JioHotstar", " - JioHotstar"]
        for suffix in suffixes where result.localizedCaseInsensitiveHasSuffix(suffix) { result.removeLast(suffix.count); break }
        if result.localizedCaseInsensitiveHasSuffix(" - \(service.displayName)") { result.removeLast(service.displayName.count + 3) }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func save() {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(items) { try? data.write(to: fileURL, options: .atomic) }
    }
}

private extension String {
    func localizedCaseInsensitiveHasSuffix(_ suffix: String) -> Bool { range(of: suffix, options: [.caseInsensitive, .anchored, .backwards]) != nil }
}

/// A saved page in the watchlist. Stores only the page title and URL, never media.
struct FavoriteItem: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var title: String
    var service: StreamingService
    var url: URL
    var dateAdded: Date
    var artwork: URL? = nil
}

/// Watchlist persisted as JSON in Application Support/Streamy/watchlist.json.
@MainActor
@Observable
final class FavoritesStore {
    /// Newest first.
    private(set) var items: [FavoriteItem] = []
    /// Last load/save error, shown in the watchlist UI.
    private(set) var lastError: String?

    @ObservationIgnored private let fileURL: URL

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
        load()
    }

    static func defaultFileURL() -> URL {
        let fileManager = FileManager.default
        let support = (try? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? fileManager.temporaryDirectory
        let directory = support.appendingPathComponent("Streamy", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("watchlist.json")
    }

    func contains(url: URL) -> Bool {
        items.contains { $0.url.absoluteString == url.absoluteString }
    }

    /// Adds a page unless its URL is already saved. Returns `false` for duplicates.
    @discardableResult
    func add(title: String, service: StreamingService, url: URL, artwork: URL? = nil) -> Bool {
        guard !contains(url: url) else { return false }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = FavoriteItem(
            id: UUID(),
            title: cleanTitle.isEmpty ? service.displayName : cleanTitle,
            service: service,
            url: url,
            dateAdded: Date(), artwork: artwork
        )
        items.insert(item, at: 0)
        save()
        return true
    }

    func remove(id: FavoriteItem.ID) {
        items.removeAll { $0.id == id }
        save()
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            items = try Self.decoder.decode([FavoriteItem].self, from: data)
        } catch {
            lastError = "Could not read watchlist: \(error.localizedDescription)"
        }
    }

    private func save() {
        do {
            let data = try Self.encoder.encode(items)
            try data.write(to: fileURL, options: .atomic)
            lastError = nil
        } catch {
            lastError = "Could not save watchlist: \(error.localizedDescription)"
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}
