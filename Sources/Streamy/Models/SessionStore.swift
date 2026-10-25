import Foundation
import Observation

/// A locally saved source page and its last reported playback state.
struct SourceSession: Codable, Sendable {
    let service: StreamingService
    var url: URL
    var title: String
    var position: Double?
    var duration: Double?
    var isLive: Bool
    var wasPlaying: Bool
}

/// Stores only safe provider pages. Authentication callbacks and credential-bearing URLs are excluded.
@MainActor @Observable
final class SessionStore {
    private struct SavedSession: Codable {
        var section = "home"
        var selectedSource: String?
        var sources: [String: SourceSession] = [:]
    }
    private(set) var error: String?
    @ObservationIgnored private var saved = SavedSession()
    @ObservationIgnored private let file = FavoritesStore.defaultFileURL().deletingLastPathComponent().appendingPathComponent("session-v1.json")
    @ObservationIgnored private var lastSave = Date.distantPast
    @ObservationIgnored private var writable = true
    @ObservationIgnored private var dirty = false
    var section: String { saved.section }
    var selectedSource: StreamingService? { saved.selectedSource.flatMap(StreamingService.init(rawValue:)) }

    init() {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do { saved = try JSONDecoder().decode(SavedSession.self, from: Data(contentsOf: file)) }
        catch { writable = false; self.error = "Your last session could not be read. Existing data has been kept." }
    }
    func source(_ service: StreamingService) -> SourceSession? {
        guard let source = saved.sources[service.rawValue], Self.canSave(source.url, service: service) else { return nil }
        return source
    }
    func select(section: String, source: StreamingService? = nil) {
        saved.section = section
        if let source { saved.selectedSource = source.rawValue }
        dirty = true; flush()
    }
    func recordPage(service: StreamingService, title: String, url: URL) {
        guard Self.canSave(url, service: service) else { return }
        if var existing = saved.sources[service.rawValue], PlaybackHistory.normalizedURL(existing.url, service: service) == PlaybackHistory.normalizedURL(url, service: service) {
            existing.url = url
            if existing.position == nil { existing.title = title }
            saved.sources[service.rawValue] = existing
        } else {
            saved.sources[service.rawValue] = SourceSession(service: service, url: url, title: title, position: nil, duration: nil, isLive: false, wasPlaying: false)
        }
        dirty = true; saveIfDue()
    }
    func recordVideo(service: StreamingService, state: VideoState, url: URL, title: String) {
        guard Self.canSave(url, service: service), service.isViewingPage(url, video: state), state.hasVideo, state.errorCode == nil,
              state.isLive || state.duration > 30 else { return }
        saved.sources[service.rawValue] = SourceSession(service: service, url: url, title: title,
                                                       position: state.isLive ? nil : state.position,
                                                       duration: state.isLive ? nil : state.duration,
                                                       isLive: state.isLive, wasPlaying: state.playing)
        dirty = true; saveIfDue()
    }
    func flush() {
        guard dirty, writable else { return }
        do { try JSONEncoder().encode(saved).write(to: file, options: .atomic); dirty = false; lastSave = Date(); error = nil }
        catch { self.error = "Your session could not be saved." }
    }
    private func saveIfDue() { if Date().timeIntervalSince(lastSave) >= 10 { flush() } }
    static func canSave(_ url: URL, service: StreamingService) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, service.owns(host: url.host ?? ""),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        let sensitive = ["code", "token", "access_token", "id_token", "refresh_token", "samlresponse", "password", "session", "sessionid", "authorization"]
        guard !(components.queryItems ?? []).contains(where: { sensitive.contains($0.name.lowercased()) }) else { return false }
        let fragment = (url.fragment ?? "").lowercased()
        guard !["access_token=", "id_token=", "refresh_token=", "token=", "code=", "samlresponse="].contains(where: fragment.contains) else { return false }
        let path = url.path.lowercased()
        return !["login", "signin", "sign-in", "oauth", "authorize", "callback", "logout"].contains(where: path.contains)
    }
}
