import Foundation

enum QualityPreference: String, CaseIterable, Identifiable {
    case best, balanced, dataSaver
    var id: String { rawValue }
    var title: String {
        switch self { case .best: "Best available"; case .balanced: "Balanced"; case .dataSaver: "Save data" }
    }
    var guidance: String {
        switch self {
        case .best: "Choose High, Best, or the highest available resolution in the service’s playback settings. Your plan, display, and player still determine the maximum."
        case .balanced: "Choose Auto in the service’s player so it can adapt to connection stability."
        case .dataSaver: "Choose a lower resolution or the service’s data-saving setting."
        }
    }
}

extension StreamingService {
    var qualityKey: String { "quality.\(rawValue)" }
    var destinationKey: String { "destination.\(rawValue)" }
    var qualityPreference: QualityPreference {
        QualityPreference(rawValue: UserDefaults.standard.string(forKey: qualityKey) ?? "best") ?? .best
    }
    var prefersSafari: Bool { UserDefaults.standard.string(forKey: destinationKey) == "safari" }
    var qualitySettingsURL: URL? {
        // Netflix exposes profile playback settings; other services use their own player menus.
        self == .netflix ? URL(string: "https://www.netflix.com/settings/playback") : nil
    }
    var compatibilityGuidance: String {
        switch self {
        case .netflix: "Netflix documents Safari for UHD on a compatible Mac, with a UHD plan and supported display connection. Embedded WebKit is not a guarantee of the same quality."
        default: "Quality depends on this service’s plan, title, player, and display support. Compare the same title in Safari if playback looks worse here."
        }
    }
    func searchURL(for query: String) -> URL {
        let base: String
        let key: String
        switch self {
        case .netflix: base = "https://www.netflix.com/search"; key = "q"
        case .youtube: base = "https://www.youtube.com/results"; key = "search_query"
        case .primevideo: base = "https://www.primevideo.com/search/ref=atv_nb_sr"; key = "phrase"
        case .sonyliv: base = "https://www.sonyliv.com/search"; key = "query"
        case .zee5: base = "https://www.zee5.com/search"; key = "q"
        case .jiohotstar: base = "https://www.hotstar.com/in/search"; key = "q"
        case .fancode: return homeURL
        default:
            guard let template = definition?.searchTemplate, !template.isEmpty,
                  let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
                  let url = URL(string: template.replacingOccurrences(of: "{query}", with: encoded)) else { return homeURL }
            return url
        }
        var components = URLComponents(string: base)
        components?.queryItems = [URLQueryItem(name: key, value: query)]
        return components?.url ?? homeURL
    }
}

extension StreamingService {
    /// Avoid treating short catalog trailers as a viewing session.
    func isViewingPage(_ url: URL, video: VideoState) -> Bool {
        guard owns(host: url.host ?? ""), video.hasVideo else { return false }
        if video.isLive { return true }
        if self == .youtube || self == .netflix { return isPlayerURL(url) }
        if self == .fancode, video.duration == 0 { return video.playing || video.position > 0 }
        return video.duration >= 300
    }

    /// Whether the address alone identifies this source's player page. False when the source has no such address.
    func isPlayerURL(_ url: URL) -> Bool {
        guard owns(host: url.host ?? "") else { return false }
        switch self {
        case .youtube: return url.path == "/watch" || url.path.hasPrefix("/shorts/") || url.path.hasPrefix("/live/")
        case .netflix: return url.path.hasPrefix("/watch/")
        case .jiohotstar: return url.path.hasSuffix("/watch")
        case .sonyliv: return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.contains { $0.name == "watch" && $0.value == "true" } ?? false
        default: return false
        }
    }
}

/// The parts of `VideoState` that menus and chrome depend on; unlike position, these rarely change.
struct PlaybackAbilities: Equatable, Sendable {
    var hasVideo = false
    var inFullscreen = false
    var canGoLive = false
    var canPictureInPicture = false

    init() {}
    init(_ video: VideoState) {
        hasVideo = video.hasVideo
        inFullscreen = video.inFullscreen
        canGoLive = video.canGoLive
        canPictureInPicture = video.canPictureInPicture
    }
}
