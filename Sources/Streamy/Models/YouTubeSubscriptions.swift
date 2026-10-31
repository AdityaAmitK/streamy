import Foundation
import Observation
import WebKit

struct YouTubeFeedVideo: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let title: String
    let channel: String
    /// YouTube's own relative label ("3 hours ago", "Streamed 1 day ago"), as of the last refresh.
    let age: String
    let duration: String?
    let isLive: Bool
    var url: URL { URL(string: "https://www.youtube.com/watch?v=\(id)")! }
    var artwork: URL { URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg")! }
}

/// The newest uploads from the channels the signed-in YouTube account follows.
///
/// One plain HTTP request for the subscriptions page, sent with the YouTube web view's own cookies, then the
/// page's embedded JSON is parsed off the main thread. Nothing renders and no web view loads. Results are cached on
/// disk, so Home shows the last list instantly and refreshes quietly at most every few minutes.
@MainActor @Observable
final class YouTubeSubscriptions {
    enum Status: Equatable { case idle, loading, signedOut, failed(String), ready }

    private(set) var videos: [YouTubeFeedVideo] = []
    private(set) var status: Status = .idle
    private(set) var updatedAt: Date?
    private(set) var isRefreshing = false
    @ObservationIgnored private var refreshing: Task<Void, Never>?
    @ObservationIgnored private let file: URL
    private static let freshFor: TimeInterval = 10 * 60
    private static let feedURL = URL(string: "https://www.youtube.com/feed/subscriptions")!

    private struct Cache: Codable { var videos: [YouTubeFeedVideo]; var updatedAt: Date }

    init() {
        file = FavoritesStore.defaultFileURL().deletingLastPathComponent().appendingPathComponent("youtube-subscriptions.json")
        if let data = try? Data(contentsOf: file), let cache = try? JSONDecoder().decode(Cache.self, from: data) {
            videos = cache.videos
            updatedAt = cache.updatedAt
            status = .ready
        }
    }

    var isStale: Bool { updatedAt.map { Date().timeIntervalSince($0) > Self.freshFor } ?? true }

    /// Refreshes when the cached list is older than a few minutes, or always when `force` is set.
    func refresh(force: Bool = false) async {
        if let refreshing { return await refreshing.value }
        guard force || isStale || status != .ready else { return }
        let task = Task { await load() }
        refreshing = task
        isRefreshing = true
        await task.value
        isRefreshing = false
        refreshing = nil
    }

    /// Forgets the list, for example after the user signs out of YouTube or clears its website data.
    func reset() {
        videos = []
        updatedAt = nil
        status = .idle
        try? FileManager.default.removeItem(at: file)
    }

    private func load() async {
        let cookieStore = WKWebsiteDataStore.default().httpCookieStore
        let cookies = await cookieStore.allCookies().filter { $0.domain.hasSuffix("youtube.com") }
        // Google's session cookies; without them the page is the signed-out sign-in prompt.
        guard cookies.contains(where: { ["SAPISID", "__Secure-3PAPISID", "LOGIN_INFO"].contains($0.name) }) else {
            if videos.isEmpty { status = .signedOut }
            return
        }
        if videos.isEmpty { status = .loading }
        var request = URLRequest(url: Self.feedURL, timeoutInterval: 12)
        request.setValue(ServiceWebController.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        for (field, value) in HTTPCookie.requestHeaderFields(with: cookies) { request.setValue(value, forHTTPHeaderField: field) }
        do {
            let (data, response) = try await Self.session.data(for: request)
            // Google rotates session cookies on any request; hand rotated values back so the YouTube page stays signed in.
            if let http = response as? HTTPURLResponse, let headers = http.allHeaderFields as? [String: String] {
                for cookie in HTTPCookie.cookies(withResponseHeaderFields: headers, for: Self.feedURL) { await cookieStore.setCookie(cookie) }
            }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw URLError(.badServerResponse)
            }
            if response.url?.host?.contains("accounts.google") == true {
                videos = []; status = .signedOut; return
            }
            let parsed = await Task.detached(priority: .utility) { Self.parse(data) }.value
            switch parsed {
            case .signedOut:
                videos = []; status = .signedOut
            case .videos(let found):
                videos = found
                updatedAt = Date()
                status = .ready
                if let data = try? JSONEncoder().encode(Cache(videos: found, updatedAt: Date())) { try? data.write(to: file, options: .atomic) }
            case .unreadable:
                if videos.isEmpty { status = .failed("YouTube’s subscriptions page couldn’t be read.") }
            }
        } catch {
            if videos.isEmpty { status = .failed("Couldn’t reach YouTube.") }
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration)
    }()

    // MARK: Parsing

    private enum Parsed: Sendable { case videos([YouTubeFeedVideo]), signedOut, unreadable }

    nonisolated private static func parse(_ data: Data) -> Parsed {
        guard let html = String(data: data, encoding: .utf8) else { return .unreadable }
        guard let start = html.range(of: "var ytInitialData = ") ?? html.range(of: "window[\"ytInitialData\"] = "),
              let end = html.range(of: ";</script>", range: start.upperBound..<html.endIndex),
              let json = try? JSONSerialization.jsonObject(with: Data(html[start.upperBound..<end.lowerBound].utf8)) else {
            return .unreadable
        }
        var found: [YouTubeFeedVideo] = []
        var seen = Set<String>()
        var sawSignIn = false
        func walk(_ value: Any) {
            guard found.count < 40 else { return }
            if let list = value as? [Any] { list.forEach(walk); return }
            guard let object = value as? [String: Any] else { return }
            for (key, child) in object {
                switch key {
                // Shorts use their own renderers and are skipped.
                case "shortsLockupViewModel", "reelShelfRenderer", "reelItemRenderer": continue
                case "lockupViewModel": if let video = lockup(child), seen.insert(video.id).inserted { found.append(video) }
                case "videoRenderer", "gridVideoRenderer": if let video = renderer(child), seen.insert(video.id).inserted { found.append(video) }
                case "signInPromoRenderer", "backgroundPromoRenderer": sawSignIn = true; walk(child)
                default: walk(child)
                }
            }
        }
        walk(json)
        if found.isEmpty { return sawSignIn ? .signedOut : .unreadable }
        // The page opens with a "Most relevant" shelf of older picks; order everything by upload time instead.
        let ordered = found.enumerated().sorted { a, b in
            let (left, right) = (secondsAgo(a.element), secondsAgo(b.element))
            return left == right ? a.offset < b.offset : left < right
        }.map(\.element)
        return .videos(Array(ordered.prefix(30)))
    }

    /// Approximate age from YouTube's label ("38 min ago", "3h ago", "Streamed 2 days ago"); unknown labels sort last.
    nonisolated private static func secondsAgo(_ video: YouTubeFeedVideo) -> Double {
        if video.isLive { return 0 }
        let label = video.age.lowercased()
        guard let match = label.firstMatch(of: /(\d+)\s*([a-z]+)/), let value = Double(match.1) else { return .infinity }
        let unit = String(match.2)
        let scale: Double = switch unit {
        case let u where u.hasPrefix("mo"): 2_592_000
        case let u where u.hasPrefix("s"): 1
        case let u where u.hasPrefix("m"): 60
        case let u where u.hasPrefix("h"): 3600
        case let u where u.hasPrefix("d"): 86_400
        case let u where u.hasPrefix("w"): 604_800
        case let u where u.hasPrefix("y"): 31_536_000
        default: .infinity
        }
        return value * scale
    }

    nonisolated private static func validID(_ id: String?) -> String? {
        guard let id, id.range(of: #"^[A-Za-z0-9_-]{11}$"#, options: .regularExpression) != nil else { return nil }
        return id
    }

    /// Current layout: `lockupViewModel` with metadata rows ([channel], [views, age]).
    nonisolated private static func lockup(_ value: Any) -> YouTubeFeedVideo? {
        guard let model = value as? [String: Any], model["contentType"] as? String == "LOCKUP_CONTENT_TYPE_VIDEO",
              let id = validID(model["contentId"] as? String),
              let meta = (model["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any],
              let title = (meta["title"] as? [String: Any])?["content"] as? String else { return nil }
        let rows = (((meta["metadata"] as? [String: Any])?["contentMetadataViewModel"] as? [String: Any])?["metadataRows"] as? [[String: Any]]) ?? []
        let parts: [[String]] = rows.map { row in
            ((row["metadataParts"] as? [[String: Any]]) ?? []).compactMap { ($0["text"] as? [String: Any])?["content"] as? String }
        }
        let badges = badgeTexts(model["contentImage"])
        let flat = parts.flatMap { $0 }
        // Scheduled premieres and streams have nothing to watch yet.
        if flat.contains(where: { $0.hasPrefix("Scheduled") || $0.hasPrefix("Premieres") }) || badges.contains("UPCOMING") { return nil }
        let isLive = badges.contains { $0.uppercased() == "LIVE" } || flat.contains { $0.contains("watching") }
        // The subscriptions feed leaves the channel out of the text rows; its avatar still names it.
        let avatarLabel = ((meta["image"] as? [String: Any])?["decoratedAvatarViewModel"] as? [String: Any])?["a11yLabel"] as? String
        let collaborators = collaboratorNames(meta["image"])
        let channel: String
        if !collaborators.isEmpty {
            // Collaborations credit every channel, as YouTube does: "S2G Movies and S2G".
            channel = collaborators.formatted(.list(type: .and))
        } else if parts.count > 1 {
            channel = parts.first?.first ?? ""
        } else if let avatarLabel {
            channel = avatarLabel.replacingOccurrences(of: "Go to channel ", with: "")
        } else if let first = flat.first, flat.count > 1, flat[1].hasPrefix("and ") {
            channel = "\(first) \(flat[1])"
        } else {
            channel = ""
        }
        let age = isLive ? "Live now" : (flat.last { $0.contains("ago") || $0.hasPrefix("Streamed") || $0.hasPrefix("Premiered") } ?? flat.last ?? "")
        let duration = badges.first { $0.range(of: #"^\d+(:\d{2}){1,2}$"#, options: .regularExpression) != nil }
        return YouTubeFeedVideo(id: id, title: title, channel: channel, age: age, duration: duration, isLive: isLive)
    }

    /// A collaboration shows a stack of avatars instead of one; tapping it opens a "Collaborators" list naming each channel.
    nonisolated private static func collaboratorNames(_ image: Any?) -> [String] {
        guard let stack = (image as? [String: Any])?["avatarStackViewModel"] else { return [] }
        var names: [String] = []
        func walk(_ value: Any) {
            if let list = value as? [Any] { list.forEach(walk); return }
            guard let object = value as? [String: Any] else { return }
            if let item = object["listItemViewModel"] as? [String: Any],
               let name = (item["title"] as? [String: Any])?["content"] as? String, !name.isEmpty, !names.contains(name) {
                names.append(name)
                return
            }
            object.values.forEach(walk)
        }
        walk(stack)
        return names
    }

    nonisolated private static func badgeTexts(_ value: Any?) -> [String] {
        var texts: [String] = []
        func walk(_ value: Any) {
            if let list = value as? [Any] { list.forEach(walk); return }
            guard let object = value as? [String: Any] else { return }
            if let badge = object["thumbnailBadgeViewModel"] as? [String: Any], let text = badge["text"] as? String { texts.append(text) }
            object.values.forEach(walk)
        }
        if let value { walk(value) }
        return texts
    }

    /// Older layout: `videoRenderer` with runs and simple text.
    nonisolated private static func renderer(_ value: Any) -> YouTubeFeedVideo? {
        guard let model = value as? [String: Any], let id = validID(model["videoId"] as? String), model["upcomingEventData"] == nil else { return nil }
        func text(_ key: String) -> String? {
            guard let node = model[key] as? [String: Any] else { return nil }
            if let simple = node["simpleText"] as? String { return simple }
            return (node["runs"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined()
        }
        guard let title = text("title"), !title.isEmpty else { return nil }
        let badges = (model["badges"] as? [[String: Any]])?.compactMap { ($0["metadataBadgeRenderer"] as? [String: Any])?["style"] as? String } ?? []
        let isLive = badges.contains("BADGE_STYLE_TYPE_LIVE_NOW")
        return YouTubeFeedVideo(id: id, title: title, channel: text("ownerText") ?? text("shortBylineText") ?? "",
                                age: isLive ? "Live now" : (text("publishedTimeText") ?? ""), duration: text("lengthText"), isLive: isLive)
    }
}
