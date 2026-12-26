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
/// Optional fields decode as absent from older files, so existing watchlists load unchanged.
struct FavoriteItem: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var title: String
    var service: StreamingService
    var url: URL
    var dateAdded: Date
    var artwork: URL? = nil
    /// Set when the person marks the title as watched. Never inferred from playback.
    var watchedAt: Date? = nil
    /// Last local edit, used to resolve sync conflicts between devices. Absent in files saved before sync existed.
    var modifiedAt: Date? = nil
    var lastModified: Date { modifiedAt ?? watchedAt ?? dateAdded }
    var isWatched: Bool { watchedAt != nil }
    /// The saved title without page boilerplate, so items saved before cleanup existed read cleanly too.
    var displayTitle: String { PageTitle.clean(title, service: service) ?? PageTitle.fallback(for: url, service: service) }
}

enum WatchlistSort: String, CaseIterable, Identifiable, Sendable {
    case recent, title, source
    var id: String { rawValue }
    var label: String {
        switch self { case .recent: "Date Added"; case .title: "Title"; case .source: "Source" }
    }
}

enum WatchlistStatus: String, CaseIterable, Identifiable, Sendable {
    case all, unwatched, watched
    var id: String { rawValue }
    var label: String {
        switch self { case .all: "All"; case .unwatched: "To Watch"; case .watched: "Watched" }
    }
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
    @ObservationIgnored fileprivate var canPersist = true
    /// Netflix items already looked up this session, so a failed lookup is not repeated.
    @ObservationIgnored private var lookedUp = Set<FavoriteItem.ID>()

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? Self.defaultFileURL()
        load()
        items.forEach(fillInNetflixArtwork)
        items.forEach(fillInYouTubeDetails)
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
        item(for: url) != nil
    }

    /// Normalize both sides so watchlists saved by earlier versions still match.
    func item(for url: URL) -> FavoriteItem? {
        items.first { PlaybackHistory.normalizedURL($0.url, service: $0.service)
            == PlaybackHistory.normalizedURL(url, service: $0.service) }
    }

    /// Adds a page unless its URL is already saved. Returns `false` for duplicates.
    @discardableResult
    func add(title: String, service: StreamingService, url: URL, artwork: URL? = nil) -> Bool {
        guard canPersist, !contains(url: url) else { return false }
        let url = PlaybackHistory.normalizedURL(url, service: service)
        let item = FavoriteItem(
            id: UUID(),
            title: PageTitle.clean(title, service: service) ?? PageTitle.fallback(for: url, service: service),
            service: service,
            url: url,
            dateAdded: Date(), artwork: artwork
        )
        items.insert(item, at: 0)
        guard save() else { items.removeAll { $0.id == item.id }; return false }
        SyncChanges.report(syncType, saved: [item.id.uuidString])
        fillInNetflixArtwork(item)
        fillInYouTubeDetails(item)
        return true
    }

    /// Netflix pages saved without artwork would show a plain red tile. Like history, read the artwork (and a
    /// real name, if the saved one is generic) from the public title page once, then keep it in the watchlist file.
    private func fillInNetflixArtwork(_ item: FavoriteItem) {
        let parts = item.url.pathComponents
        guard item.service == .netflix, item.artwork == nil,
              let kind = parts.firstIndex(where: { $0 == "title" || $0 == "watch" }), kind + 1 < parts.count,
              parts[kind + 1].allSatisfy(\.isNumber),
              let titleURL = URL(string: "https://www.netflix.com/title/\(parts[kind + 1])"),
              lookedUp.insert(item.id).inserted else { return }
        Task { [weak self] in
            guard let details = await PlaybackHistory.lookUpNetflixTitle(titleURL), let artwork = details.artwork,
                  let self, let index = self.items.firstIndex(where: { $0.id == item.id }), self.items[index].artwork == nil else { return }
            self.items[index].artwork = artwork
            if PageTitle.clean(self.items[index].title, service: .netflix) == nil, let title = details.title { self.items[index].title = title }
            self.items[index].modifiedAt = Date()
            if self.save() { SyncChanges.report(self.syncType, saved: [item.id.uuidString]) }
        }
    }

    /// A YouTube link saved from a page can carry the hover-preview player's control text as its title, or no
    /// thumbnail. YouTube's public oEmbed endpoint names the video; the fix is saved and synced once.
    private func fillInYouTubeDetails(_ item: FavoriteItem) {
        let junkTitle = item.title.contains("Tap to unmute")
        guard item.service == .youtube, junkTitle || item.artwork == nil,
              let videoID = URLComponents(url: item.url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "v" })?.value,
              !videoID.isEmpty, lookedUp.insert(item.id).inserted else { return }
        Task { [weak self] in
            struct OEmbed: Decodable { let title: String }
            var components = URLComponents(string: "https://www.youtube.com/oembed")!
            components.queryItems = [URLQueryItem(name: "format", value: "json"), URLQueryItem(name: "url", value: "https://www.youtube.com/watch?v=\(videoID)")]
            let embed = try? await JSONDecoder().decode(OEmbed.self, from: URLSession.shared.data(from: components.url!).0)
            guard let self, let index = self.items.firstIndex(where: { $0.id == item.id }) else { return }
            var updated = self.items[index]
            if junkTitle, let title = embed.flatMap({ PageTitle.clean($0.title, service: .youtube) }) { updated.title = title }
            if updated.artwork == nil { updated.artwork = URL(string: "https://i.ytimg.com/vi/\(videoID)/hqdefault.jpg") }
            guard updated != self.items[index] else { return }
            updated.modifiedAt = Date()
            self.items[index] = updated
            if self.save() { SyncChanges.report(self.syncType, saved: [item.id.uuidString]) }
        }
    }

    func remove(id: FavoriteItem.ID) {
        items.removeAll { $0.id == id }
        if save() { SyncChanges.report(syncType, deleted: [id.uuidString]) }
    }

    func setWatched(_ watched: Bool, id: FavoriteItem.ID) {
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].isWatched != watched else { return }
        items[index].watchedAt = watched ? Date() : nil
        items[index].modifiedAt = Date()
        if save() { SyncChanges.report(syncType, saved: [id.uuidString]) }
    }

    var unwatchedCount: Int { items.count(where: { !$0.isWatched }) }

    /// Sources that have at least one saved item, in display order.
    var sources: [StreamingService] {
        var seen = Set<StreamingService>()
        return items.map(\.service).filter { seen.insert($0).inserted }.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// Filters by title or source name, then sorts. Ties keep newest first so order is stable.
    func items(matching query: String, source: StreamingService?, status: WatchlistStatus, sort: WatchlistSort) -> [FavoriteItem] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        func matchesSelection(_ item: FavoriteItem) -> Bool {
            (source == nil || item.service == source)
                && (status == .all || (status == .watched) == item.isWatched)
        }
        func matchesQuery(_ item: FavoriteItem, title: @autoclosure () -> String) -> Bool {
            term.isEmpty || title().localizedStandardContains(term) || item.service.displayName.localizedStandardContains(term)
        }

        if sort == .title {
            let titled = items.compactMap { item -> (item: FavoriteItem, title: String)? in
                guard matchesSelection(item) else { return nil }
                let title = item.displayTitle
                return matchesQuery(item, title: title) ? (item, title) : nil
            }
            return titled.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }.map(\.item)
        }

        let filtered = items.filter { matchesSelection($0) && matchesQuery($0, title: $0.displayTitle) }
        if sort == .recent { return filtered.sorted { $0.dateAdded > $1.dateAdded } }
        return filtered.sorted {
            let order = $0.service.displayName.localizedStandardCompare($1.service.displayName)
            return order == .orderedSame ? $0.dateAdded > $1.dateAdded : order == .orderedAscending
        }
    }

    private func load() {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            items = try Self.decoder.decode([FavoriteItem].self, from: data)
        } catch {
            canPersist = false
            lastError = "Could not read watchlist: \(error.localizedDescription)"
        }
    }

    @discardableResult
    fileprivate func save() -> Bool {
        guard canPersist else { return false }
        do {
            let data = try Self.encoder.encode(items)
            try data.write(to: fileURL, options: .atomic)
            lastError = nil
            return true
        } catch {
            lastError = "Could not save watchlist: \(error.localizedDescription)"
            return false
        }
    }

    fileprivate static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    fileprivate static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

extension FavoritesStore: SyncSource {
    var syncType: String { "WatchlistItem" }
    var syncIDs: [String] { items.map(\.id.uuidString) }
    func syncModified(for id: String) -> Date? { items.first { $0.id.uuidString == id }?.lastModified }
    func syncPayload(for id: String) -> (data: Data, modified: Date)? {
        guard let item = items.first(where: { $0.id.uuidString == id }), let data = try? Self.encoder.encode(item) else { return nil }
        return (data, item.lastModified)
    }
    func applySynced(id: String, data: Data, modified: Date) {
        guard canPersist, var item = try? Self.decoder.decode(FavoriteItem.self, from: data) else { return }
        item.modifiedAt = modified
        // The same page saved separately on two devices (or shared from the YouTube app) is kept once. Every device
        // keeps the copy with the lower ID and deletes the other, so all of them converge on the same record.
        if let existing = self.item(for: item.url), existing.id != item.id {
            let loser = item.id.uuidString < existing.id.uuidString ? existing.id : item.id
            Task { @MainActor in SyncChanges.report(self.syncType, deleted: [loser.uuidString]) }
            guard loser == existing.id else { return }
            items.removeAll { $0.id == existing.id }
        }
        if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = item }
        else { items.insert(item, at: items.firstIndex { $0.dateAdded < item.dateAdded } ?? items.endIndex) }
        save()
    }
    func applySyncedDeletion(id: String) {
        guard canPersist else { return }
        items.removeAll { $0.id.uuidString == id }
        save()
    }
    func resetSynced() {
        items.removeAll()
        canPersist = true
        lastError = nil
        save()
    }
}
