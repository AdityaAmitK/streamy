import Foundation
import Observation

struct PlaybackItem: Identifiable, Codable, Sendable {
    var id: String { "\(service.rawValue):\(url.absoluteString)" }
    var service: StreamingService
    var url: URL
    var title: String
    var artwork: URL?
    var position: Double
    var duration: Double
    var updatedAt: Date
    var completed: Bool
    var progress: Double { hasPlausibleDuration ? min(position / duration, 1) : 0 }
    /// Live streams can report a sentinel length (~2^32 seconds); anything past a day is not a real runtime.
    var hasPlausibleDuration: Bool { Self.isPlausible(duration: duration) }
    static func isPlausible(duration: Double) -> Bool { duration.isFinite && duration > 0 && duration <= 24 * 3600 }
    var remaining: String { Duration.seconds(max(0, duration - position)).formatted(.time(pattern: .hourMinuteSecond)) }
    /// Started and worth resuming. Titles stopped in their last couple of minutes (usually the credits) count as finished.
    var isInProgress: Bool {
        guard !completed, position > 5, hasPlausibleDuration else { return false }
        return !(progress >= 0.85 && duration - position < 120)
    }
}

@MainActor @Observable
final class PlaybackHistory {
    private(set) var items: [PlaybackItem] = [] {
        didSet {
            indexByServiceURL = nil
            indexByID = nil
        }
    }
    private(set) var error: String?
    @ObservationIgnored private let file: URL
    @ObservationIgnored fileprivate var canPersist = true
    @ObservationIgnored private var lastSave = Date.distantPast
    /// Netflix titles already looked up this session, so playback updates don't repeat the request.
    @ObservationIgnored private var lookedUp = Set<String>()
    @ObservationIgnored private var indexByServiceURL: [StreamingService: [URL: Int]]?
    @ObservationIgnored private var indexByID: [String: Int]?

    init() {
        file = FavoritesStore.defaultFileURL().deletingLastPathComponent().appendingPathComponent("playback.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            items = try JSONDecoder().decode([PlaybackItem].self, from: Data(contentsOf: file))
            for index in items.indices { items[index].url = Self.normalizedURL(items[index].url, service: items[index].service) }
        }
        catch { canPersist = false; self.error = "Viewing history could not be read: \(error.localizedDescription)" }
        items.forEach(fillInNetflixDetails)
    }

    var continuing: [PlaybackItem] { items.filter(\.isInProgress) }

    #if os(macOS)
    func record(service: StreamingService, url: URL, title: String, state: VideoState) {
        guard !state.isLive, state.errorCode == nil, service.isViewingPage(url, video: state), state.duration > 30,
              PlaybackItem.isPlausible(duration: state.duration), state.position.isFinite, state.position > 0, !title.isEmpty else { return }
        let url = Self.normalizedURL(url, service: service)
        let id = "\(service.rawValue):\(url.absoluteString)"
        let existing = items.first { $0.id == id }
        guard state.playing || existing != nil else { return }
        // Keep a specific title once seen; providers often fall back to their site name while the player is idle.
        let bestTitle = PlaybackItem.isGeneric(title, service: service) ? (existing?.title ?? title) : title
        let item = PlaybackItem(service: service, url: url, title: bestTitle, artwork: state.artwork ?? existing?.artwork,
                                position: state.position, duration: state.duration, updatedAt: Date(),
                                completed: state.ended || state.position / state.duration >= 0.95)
        items.removeAll { $0.id == id }
        items.insert(item, at: 0)
        items = Array(items.prefix(100))
        fillInNetflixDetails(item)
        if !state.playing || Date().timeIntervalSince(lastSave) >= 10, save() { SyncChanges.report(syncType, saved: [id]) }
    }

    #endif

    #if os(iOS)
    /// Notes a title opened in its service's app from this iPhone or iPad, so History lists it to come back to.
    /// The service's app plays it, so there is no position to keep; an entry the Mac already tracks keeps its own.
    func recordOpened(service: StreamingService, url: URL, title: String, artwork: URL?) {
        let url = Self.normalizedURL(url, service: service)
        let id = "\(service.rawValue):\(url.absoluteString)"
        let existing = items.first { $0.id == id }
        let item = PlaybackItem(service: service, url: url, title: title, artwork: artwork ?? existing?.artwork,
                                position: existing?.position ?? 0, duration: existing?.duration ?? 0, updatedAt: Date(),
                                completed: existing?.completed ?? false)
        items.removeAll { $0.id == id }
        items.insert(item, at: 0)
        items = Array(items.prefix(100))
        if save() { SyncChanges.report(syncType, saved: [id]) }
    }
    #endif

    func remove(_ item: PlaybackItem) { items.removeAll { $0.id == item.id }; if save() { SyncChanges.report(syncType, deleted: [item.id]) } }
    /// Puts back an item removed by mistake, in its original recency order.
    func restore(_ item: PlaybackItem) {
        guard !items.contains(where: { $0.id == item.id }) else { return }
        items.insert(item, at: items.firstIndex { $0.updatedAt < item.updatedAt } ?? items.endIndex)
        if save() { SyncChanges.report(syncType, saved: [item.id]) }
    }
    func clear() { let ids = items.map(\.id); items.removeAll(); if save() { SyncChanges.report(syncType, deleted: ids) } }
    func remove(service: StreamingService) {
        let ids = items.filter { $0.service == service }.map(\.id)
        items.removeAll { $0.service == service }
        if save() { SyncChanges.report(syncType, deleted: ids) }
    }
    func flush() { if !items.isEmpty { save() } }

    /// Netflix's player exposes neither artwork nor a usable page title, so history would show "Netflix" on a red
    /// tile. The public title page (no sign-in) names the film or show and carries its landscape artwork; an
    /// episode's ID redirects to its show.
    private func fillInNetflixDetails(_ item: PlaybackItem) {
        guard item.service == .netflix, item.artwork == nil || item.hasGenericTitle,
              item.url.pathComponents.count == 3, item.url.pathComponents[1] == "watch",
              let titleURL = URL(string: "https://www.netflix.com/title/\(item.url.lastPathComponent)"),
              lookedUp.insert(item.id).inserted else { return }
        Task { [weak self] in
            guard let details = await Self.lookUpNetflixTitle(titleURL),
                  let self, let index = self.items.firstIndex(where: { $0.id == item.id }) else { return }
            if self.items[index].artwork == nil { self.items[index].artwork = details.artwork }
            if self.items[index].hasGenericTitle, let title = details.title { self.items[index].title = title }
            if self.save() { SyncChanges.report(self.syncType, saved: [item.id]) }
        }
    }

    private static let lookupSession = URLSession(configuration: .ephemeral)

    /// Reads the film or show name and landscape artwork from a public Netflix title page.
    static func lookUpNetflixTitle(_ titleURL: URL) async -> (title: String?, artwork: URL?)? {
        var request = URLRequest(url: titleURL, timeoutInterval: 15)
        request.setValue(ServiceWebController.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, _) = try? await lookupSession.data(for: request) else { return nil }
        return await Task.detached(priority: .utility, operation: { netflixDetails(data) }).value
    }

    nonisolated private static func netflixDetails(_ data: Data) -> (title: String?, artwork: URL?)? {
        guard let html = String(data: data, encoding: .utf8) else { return nil }
        func meta(_ property: String) -> String? {
            guard let match = html.firstMatch(of: try! Regex("property=\"\(property)\" content=\"([^\"]*)\"")),
                  let value = match.output[1].substring else { return nil }
            return String(value)
                .replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&quot;", with: "\"")
                .replacingOccurrences(of: "&#x27;", with: "'").replacingOccurrences(of: "&#39;", with: "'")
        }
        var title = meta("og:title")
        if let value = title {
            var name = value
            if name.hasPrefix("Watch ") { name.removeFirst(6) }
            if let bar = name.range(of: " | Netflix", options: .backwards) { name = String(name[..<bar.lowerBound]) }
            name = name.trimmingCharacters(in: .whitespaces)
            title = name.isEmpty || name == "Netflix" ? nil : name
        }
        let artwork = meta("og:image").flatMap(URL.init(string:))
        return title == nil && artwork == nil ? nil : (title, artwork)
    }

    static func normalizedURL(_ url: URL, service: StreamingService) -> URL {
        if url.baseURL == nil {
            let raw = url.absoluteString
            let prefixLen = raw.hasPrefix("https://") ? 8 : (raw.hasPrefix("http://") ? 7 : 0)
            if prefixLen > 0 {
                let tailAll = raw.dropFirst(prefixLen)
                if tailAll.utf8.allSatisfy({ b in
                    b > 32 && b < 127 && b != UInt8(ascii: "#") && b != UInt8(ascii: "%")
                        && b != UInt8(ascii: ":") && b != UInt8(ascii: "@")
                }) {
                    if !tailAll.utf8.contains(UInt8(ascii: "?")) {
                        if service != .youtube {
                            return url
                        }
                        if raw.hasPrefix("https://www.youtube.com/"),
                           !raw.contains("/shorts/"), !raw.contains("/live/"), !raw.contains("/embed/") {
                            return url
                        }
                    } else if service == .youtube, raw.hasPrefix("https://www.youtube.com/watch?v=") {
                        let tail = raw.dropFirst("https://www.youtube.com/watch?v=".count)
                        if !tail.isEmpty, tail.utf8.allSatisfy({ b in
                            (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 45 || b == 95
                        }) {
                            return url
                        }
                    }
                }
            }
        }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let host = components.host?.lowercased() ?? ""
        if service == .youtube, host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com") {
            let parts = components.path.split(separator: "/")
            let videoID: String?
            if host == "youtu.be" { videoID = parts.first.map(String.init) }
            else if parts.count == 2, ["shorts", "live", "embed"].contains(String(parts[0])) { videoID = String(parts[1]) }
            else if components.path == "/watch" { videoID = components.queryItems?.first { $0.name == "v" }?.value }
            else { videoID = nil }
            if let videoID, !videoID.isEmpty {
                components.scheme = "https"
                components.host = "www.youtube.com"
                components.port = nil
                components.path = "/watch"
                components.queryItems = [URLQueryItem(name: "v", value: videoID)]
            }
        } else if service == .netflix, components.path.hasPrefix("/watch/") {
            components.queryItems = nil
        } else {
            components.queryItems = components.queryItems?.filter { !$0.name.hasPrefix("utm_") }
        }
        components.fragment = nil
        return components.url ?? url
    }

    @discardableResult
    fileprivate func save() -> Bool {
        save(items)
    }

    private func save(_ snapshot: [PlaybackItem]) -> Bool {
        guard canPersist else { return false }
        do {
            try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
            lastSave = Date()
            error = nil
            return true
        } catch { self.error = "Viewing history could not be saved: \(error.localizedDescription)"; return false }
    }
}

extension PlaybackHistory: SyncSource {
    var syncType: String { "HistoryItem" }
    var syncIDs: [String] { items.map(\.id) }
    func syncPayload(for id: String) -> (data: Data, modified: Date)? {
        guard let index = ensureIDIndex()[id] else { return nil }
        let item = items[index]
        guard let data = try? JSONEncoder().encode(item) else { return nil }
        return (data, item.updatedAt)
    }
    func applySyncPage(_ changes: [LibrarySyncChange]) -> Bool {
        guard canPersist else { return true }
        let decoder = JSONDecoder()
        var updated = items.map { (id: $0.id, item: $0) }
        var changed = false
        for change in changes {
            let local = updated.first { $0.id == change.itemId }
            guard change.shouldApply(over: local?.item.updatedAt) else { continue }
            if change.deleted {
                guard local != nil else { continue }
                updated.removeAll { $0.id == change.itemId }
            } else {
                guard let item = try? decoder.decode(PlaybackItem.self, from: Data(change.data.utf8)) else { continue }
                let id = item.id
                updated.removeAll { $0.id == id }
                let offset = updated.firstIndex { $0.item.updatedAt < item.updatedAt } ?? updated.endIndex
                updated.insert((id, item), at: offset)
                // Evictions affect the following rows in this page, just as they do on individual writes.
                if updated.count > 100 { updated.removeLast(updated.count - 100) }
            }
            changed = true
        }
        guard changed else { return true }
        let snapshot = updated.map(\.item)
        guard save(snapshot) else { return false }
        items = snapshot
        return true
    }
    func resetSynced() {
        items.removeAll()
        canPersist = true
        save()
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
        let fallback = PageTitle.fromAddress(url) ?? ("Continue on \(service.displayName)", nil)
        guard !hasGenericTitle, let value = PageTitle.clean(title, service: service) else { return fallback }
        if let range = value.range(of: #"\s+Episode(\s+no\.?)?\s+(\d+)$"#, options: [.regularExpression, .caseInsensitive]) {
            let number = value[range].split(separator: " ").last.map(String.init) ?? ""
            return (String(value[..<range.lowerBound]), "Episode \(number)")
        }
        if let range = value.range(of: " · ") {
            return (String(value[..<range.lowerBound]), String(value[range.upperBound...]))
        }
        return (value, nil)
    }
}

extension PlaybackHistory {
    fileprivate func ensureIDIndex() -> [String: Int] {
        if let indexByID { return indexByID }
        var map: [String: Int] = [:]
        map.reserveCapacity(items.count)
        for (index, item) in items.enumerated() {
            let key = item.id
            if map[key] == nil { map[key] = index }
        }
        indexByID = map
        return map
    }

    private func ensureServiceURLIndex() -> [StreamingService: [URL: Int]] {
        if let indexByServiceURL { return indexByServiceURL }
        var map: [StreamingService: [URL: Int]] = [:]
        for (index, item) in items.enumerated() {
            if map[item.service]?[item.url] == nil {
                map[item.service, default: [:]][item.url] = index
            }
        }
        indexByServiceURL = map
        return map
    }

    /// The playback record for a saved page, matched with the same URL normalization history uses.
    func entry(for item: FavoriteItem) -> PlaybackItem? {
        guard !items.isEmpty, let table = ensureServiceURLIndex()[item.service] else { return nil }
        let url = Self.normalizedURL(item.url, service: item.service)
        return table[url].map { items[$0] }
    }
}
