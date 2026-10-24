import Foundation
import Observation

/// A saved page in the watchlist. Stores only the page title and URL, never media.
struct FavoriteItem: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var title: String
    var service: StreamingService
    var url: URL
    var dateAdded: Date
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
    func add(title: String, service: StreamingService, url: URL) -> Bool {
        guard !contains(url: url) else { return false }
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let item = FavoriteItem(
            id: UUID(),
            title: cleanTitle.isEmpty ? service.displayName : cleanTitle,
            service: service,
            url: url,
            dateAdded: Date()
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
