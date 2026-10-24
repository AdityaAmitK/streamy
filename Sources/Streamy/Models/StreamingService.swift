import AppKit
import SwiftUI

/// The streaming services Streamy hosts. Each one maps to a persistent web view
/// that loads the service's official website.
enum StreamingService: String, CaseIterable, Identifiable, Hashable, Codable, Sendable {
    case netflix
    case youtube
    case sonyliv
    case primevideo
    case zee5
    case jiohotstar

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .netflix: "Netflix"
        case .youtube: "YouTube"
        case .sonyliv: "SonyLIV"
        case .primevideo: "Prime Video"
        case .zee5: "ZEE5"
        case .jiohotstar: "JioHotstar"
        }
    }

    var homeURL: URL {
        switch self {
        case .netflix: URL(string: "https://www.netflix.com/browse")!
        case .youtube: URL(string: "https://www.youtube.com")!
        case .sonyliv: URL(string: "https://www.sonyliv.com")!
        case .primevideo: URL(string: "https://www.primevideo.com")!
        case .zee5: URL(string: "https://www.zee5.com")!
        case .jiohotstar: URL(string: "https://www.hotstar.com/in")!
        }
    }

    /// Hosts that belong to this service. Navigations to these hosts stay in the service's view.
    /// Includes the sign-in hosts each service relies on, so login flows are not bounced out to the browser.
    var allowedHostSuffixes: [String] {
        switch self {
        case .netflix: ["netflix.com"]
        case .youtube: ["youtube.com", "youtu.be", "accounts.google.com"]
        case .sonyliv: ["sonyliv.com"]
        case .primevideo: ["primevideo.com", "amazon.com", "amazon.in", "amazon.co.uk"]
        case .zee5: ["zee5.com"]
        case .jiohotstar: ["hotstar.com", "jiohotstar.com"]
        }
    }

    var symbolName: String {
        switch self {
        case .netflix: "film.fill"
        case .youtube: "play.rectangle.fill"
        case .sonyliv: "tv.fill"
        case .primevideo: "play.tv.fill"
        case .zee5: "sparkles.tv.fill"
        case .jiohotstar: "star.fill"
        }
    }

    var accentColor: Color {
        switch self {
        case .netflix: Color(red: 0.90, green: 0.04, blue: 0.08)
        case .youtube: Color(red: 1.00, green: 0.00, blue: 0.00)
        case .sonyliv: Color(red: 0.96, green: 0.42, blue: 0.11)
        case .primevideo: Color(red: 0.00, green: 0.66, blue: 0.88)
        case .zee5: Color(red: 0.51, green: 0.19, blue: 0.78)
        case .jiohotstar: Color(red: 0.20, green: 0.33, blue: 0.95)
        }
    }

    /// The service's real app icon, bundled from its official site (Resources/ServiceIcons/<rawValue>.png).
    var iconImage: NSImage? {
        guard let url = Bundle.main.url(forResource: rawValue, withExtension: "png", subdirectory: "ServiceIcons") else { return nil }
        return NSImage(contentsOf: url)
    }

    /// True when `host` is this service's own domain or a subdomain of it.
    func owns(host: String) -> Bool {
        let host = host.lowercased()
        return allowedHostSuffixes.contains { suffix in
            host == suffix || host.hasSuffix("." + suffix)
        }
    }
}

extension StreamingService {
    /// Services in the user's saved order (comma-separated raw values); unknown or missing ones are appended.
    static func ordered(_ savedOrder: String) -> [StreamingService] {
        var result: [StreamingService] = []
        for raw in savedOrder.split(separator: ",") {
            if let service = StreamingService(rawValue: String(raw)), !result.contains(service) { result.append(service) }
        }
        return result + allCases.filter { !result.contains($0) }
    }
}
