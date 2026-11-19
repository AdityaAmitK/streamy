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
    private(set) var items: [PlaybackItem] = []
    private(set) var error: String?
    @ObservationIgnored private let file: URL
    @ObservationIgnored private var canPersist = true
    @ObservationIgnored private var lastSave = Date.distantPast
    /// Netflix titles already looked up this session, so playback updates don't repeat the request.
    @ObservationIgnored private var lookedUp = Set<String>()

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
        if !state.playing || Date().timeIntervalSince(lastSave) >= 10 { save() }
    }

    func remove(_ item: PlaybackItem) { items.removeAll { $0.id == item.id }; save() }
    /// Puts back an item removed by mistake, in its original recency order.
    func restore(_ item: PlaybackItem) {
        guard !items.contains(where: { $0.id == item.id }) else { return }
        items.insert(item, at: items.firstIndex { $0.updatedAt < item.updatedAt } ?? items.endIndex)
        save()
    }
    func clear() { items.removeAll(); save() }
    func remove(service: StreamingService) { items.removeAll { $0.service == service }; save() }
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
            self.save()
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

    private func save() {
        guard canPersist else { return }
        do {
            try JSONEncoder().encode(items).write(to: file, options: .atomic)
            lastSave = Date()
            error = nil
        } catch { self.error = "Viewing history could not be saved: \(error.localizedDescription)" }
    }
}
