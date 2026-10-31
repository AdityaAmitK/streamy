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
    var progress: Double { duration > 0 ? min(position / duration, 1) : 0 }
    var remaining: String { Duration.seconds(max(0, duration - position)).formatted(.time(pattern: .hourMinuteSecond)) }
    /// Started and worth resuming. Titles stopped in their last couple of minutes (usually the credits) count as finished.
    var isInProgress: Bool {
        guard !completed, position > 5 else { return false }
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

    init() {
        file = FavoritesStore.defaultFileURL().deletingLastPathComponent().appendingPathComponent("playback.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do { items = try JSONDecoder().decode([PlaybackItem].self, from: Data(contentsOf: file)) }
        catch { canPersist = false; self.error = "Viewing history could not be read: \(error.localizedDescription)" }
    }

    var continuing: [PlaybackItem] { items.filter(\.isInProgress) }

    func record(service: StreamingService, url: URL, title: String, state: VideoState) {
        guard !state.isLive, state.errorCode == nil, service.isViewingPage(url, video: state), state.duration > 30,
              state.position > 0, !title.isEmpty else { return }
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

    static func normalizedURL(_ url: URL, service: StreamingService) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        if service == .youtube, components.path == "/watch" {
            components.queryItems = components.queryItems?.filter { $0.name == "v" }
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
