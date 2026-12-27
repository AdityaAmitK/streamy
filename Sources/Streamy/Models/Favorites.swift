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
    private(set) var items: [FavoriteItem] = [] {
        didSet {
            indexByID = nil
            indexByURL = nil
        }
    }
    /// Last load/save error, shown in the watchlist UI.
    private(set) var lastError: String?

    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored fileprivate var canPersist = true
    /// Netflix items already looked up this session, so a failed lookup is not repeated.
    @ObservationIgnored private var lookedUp = Set<FavoriteItem.ID>()
    @ObservationIgnored private var indexByID: [String: Int]?
    @ObservationIgnored private var indexByURL: [StreamingService: [URL: Int]]?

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
        guard !items.isEmpty else { return nil }
        let byURL = ensureURLIndex()
        var bestIndex: Int?
        for (service, table) in byURL {
            let key = PlaybackHistory.normalizedURL(url, service: service)
            if let index = table[key], bestIndex.map({ index < $0 }) ?? true {
                bestIndex = index
            }
        }
        return bestIndex.map { items[$0] }
    }

    private func ensureIDIndex() -> [String: Int] {
        if let indexByID { return indexByID }
        var map: [String: Int] = [:]
        map.reserveCapacity(items.count)
        for (index, item) in items.enumerated() {
            let key = item.id.uuidString
            if map[key] == nil { map[key] = index }
        }
        indexByID = map
        return map
    }

    private func ensureURLIndex() -> [StreamingService: [URL: Int]] {
        if let indexByURL { return indexByURL }
        var map: [StreamingService: [URL: Int]] = [:]
        for (index, item) in items.enumerated() {
            let key = PlaybackHistory.normalizedURL(item.url, service: item.service)
            if map[item.service]?[key] == nil {
                map[item.service, default: [:]][key] = index
            }
        }
        indexByURL = map
        return map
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
        save(items)
    }

    private func save(_ snapshot: [FavoriteItem]) -> Bool {
        guard canPersist else { return false }
        do {
            let data = try Self.encoder.encode(snapshot)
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
    func syncPayload(for id: String) -> (data: Data, modified: Date)? {
        guard let index = ensureIDIndex()[id] else { return nil }
        let item = items[index]
        guard let data = try? Self.encoder.encode(item) else { return nil }
        return (data, item.lastModified)
    }
    func applySyncPage(_ changes: [LibrarySyncChange]) -> Bool {
        guard canPersist else { return true }
        var draft = SyncPageItems(items, indexed: changes.count > 1)
        var changed = false
        var deletions: [String] = []
        for change in changes {
            let local = draft.first(withID: change.itemId)
            guard change.shouldApply(over: local?.lastModified) else { continue }
            if change.deleted {
                guard local != nil else { continue }
                draft.remove(id: change.itemId)
            } else {
                guard var item = try? Self.decoder.decode(FavoriteItem.self, from: Data(change.data.utf8)) else { continue }
                item.modifiedAt = change.modifiedDate
                // The same page saved independently on two devices keeps the lower UUID.
                if let existing = draft.first(matching: item.url), existing.id != item.id {
                    let existingID = existing.id.uuidString
                    let incomingID = item.id.uuidString
                    let loser = max(incomingID, existingID)
                    deletions.append(loser)
                    guard loser == existingID else { continue }
                    draft.remove(id: existingID)
                }
                draft.upsert(item)
            }
            changed = true
        }
        if changed {
            let updated = draft.snapshot
            guard save(updated) else { return false }
            items = updated
        }
        SyncChanges.report(syncType, deleted: deletions)
        return true
    }
    func resetSynced() {
        items.removeAll()
        canPersist = true
        lastError = nil
        save()
    }
}

/// Slots stay fixed while their display order changes. Buckets retain all matches from older files,
/// including repeated IDs or equivalent URLs, so a lookup can still take the first in display order.
@MainActor
private struct SyncPageItems {
    private var rows: [FavoriteItem]
    private var order: [Int]
    private var removed = Set<Int>()
    private var ids: [String: Set<Int>]?
    private var urls: [StreamingService: [URL: Set<Int>]]?
    private var dateOrdered: Bool

    init(_ items: [FavoriteItem], indexed: Bool) {
        rows = items
        order = Array(items.indices)
        dateOrdered = indexed && zip(items, items.dropFirst()).allSatisfy { $0.dateAdded >= $1.dateAdded }
        // A single live change can find its row before reaching most of a large watchlist.
        if indexed {
            ids = [:]
            for slot in order { ids?[rows[slot].id.uuidString, default: []].insert(slot) }
        }
    }

    var snapshot: [FavoriteItem] {
        if removed.isEmpty { return order.map { rows[$0] } }
        return order.compactMap { removed.contains($0) ? nil : rows[$0] }
    }

    func first(withID id: String) -> FavoriteItem? {
        slot(withID: id).map { rows[$0] }
    }

    mutating func first(matching url: URL) -> FavoriteItem? {
        if ids == nil {
            let slot = order.first {
                let item = rows[$0]
                return PlaybackHistory.normalizedURL(item.url, service: item.service)
                    == PlaybackHistory.normalizedURL(url, service: item.service)
            }
            return slot.map { rows[$0] }
        }
        if urls == nil {
            urls = [:]
            for slot in order where !removed.contains(slot) { indexURL(at: slot) }
        }
        var matches = Set<Int>()
        for (service, buckets) in urls ?? [:] {
            let key = PlaybackHistory.normalizedURL(url, service: service)
            if let slots = buckets[key] { matches.formUnion(slots) }
        }
        return firstSlot(in: matches).map { rows[$0] }
    }

    mutating func remove(id: String) {
        if ids == nil {
            order.removeAll { rows[$0].id.uuidString == id }
            return
        }
        guard let slots = ids?.removeValue(forKey: id) else { return }
        removed.formUnion(slots)
        for slot in slots { removeURL(at: slot) }
    }

    mutating func upsert(_ item: FavoriteItem) {
        if let slot = slot(withID: item.id.uuidString) {
            let previous = rows[slot]
            let urlChanged = previous.url != item.url || previous.service != item.service
            if urlChanged { removeURL(at: slot) }
            if previous.dateAdded != item.dateAdded { dateOrdered = false }
            rows[slot] = item
            if urlChanged { indexURL(at: slot) }
        } else {
            let offset = insertionOffset(for: item.dateAdded)
            let slot = rows.count
            rows.append(item)
            order.insert(slot, at: offset)
            ids?[item.id.uuidString, default: []].insert(slot)
            indexURL(at: slot)
        }
    }

    private func slot(withID id: String) -> Int? {
        guard let ids else { return order.first { rows[$0].id.uuidString == id } }
        return firstSlot(in: ids[id] ?? [])
    }

    private func firstSlot(in matches: Set<Int>) -> Int? {
        if matches.count <= 1 { return matches.first }
        return order.first { matches.contains($0) }
    }

    private mutating func indexURL(at slot: Int) {
        guard urls != nil else { return }
        let item = rows[slot]
        let key = PlaybackHistory.normalizedURL(item.url, service: item.service)
        urls?[item.service, default: [:]][key, default: []].insert(slot)
    }

    private mutating func removeURL(at slot: Int) {
        guard urls != nil else { return }
        let item = rows[slot]
        let key = PlaybackHistory.normalizedURL(item.url, service: item.service)
        urls?[item.service, default: [:]][key]?.remove(slot)
        if urls?[item.service]?[key]?.isEmpty == true { urls?[item.service]?.removeValue(forKey: key) }
    }

    private func insertionOffset(for date: Date) -> Int {
        // Same-ID edits replace in place, even if they change dateAdded. Preserve the first-older rule
        // on such lists and on older files already out of order.
        guard dateOrdered else {
            return order.firstIndex { !removed.contains($0) && rows[$0].dateAdded < date } ?? order.endIndex
        }
        // Removed slots still partition a date-ordered list without affecting the visible insertion point.
        var lower = 0
        var upper = order.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if rows[order[middle]].dateAdded < date { upper = middle }
            else { lower = middle + 1 }
        }
        return lower
    }
}
