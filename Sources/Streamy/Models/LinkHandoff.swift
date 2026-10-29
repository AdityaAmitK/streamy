import Foundation

/// Links other apps hand Streamy: which ones it takes, and the list of those
/// sites it publishes for a browser that sends them here.
///
/// Search (and any browser that reads it) looks for
/// `~/Library/Application Support/<bundle id>/search-links.json`, shaped
/// `{"hosts": ["youtube.com", …]}`, and sends links to those sites here
/// instead of opening them itself. The list follows Streamy's sources, so a
/// source added here routes from the browser without touching its settings.
enum LinkHandoff {
    /// Sites a service signs in or shops through: part of a service while
    /// browsing it, but never a link Streamy takes from outside.
    static let refused: Set<String> = ["accounts.google.com", "amazon.com", "amazon.in", "amazon.co.uk"]

    /// The service an incoming link belongs to, if Streamy takes it.
    static func service(for url: URL, in services: [StreamingService] = StreamingService.allCases) -> StreamingService? {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host?.lowercased() else { return nil }
        return services.first { service in
            service.allowedHostSuffixes.contains { domain in
                !refused.contains(domain) && (host == domain || host.hasSuffix("." + domain))
            }
        }
    }

    /// Every site Streamy takes from outside, once each.
    static func hosts(in services: [StreamingService] = StreamingService.allCases) -> [String] {
        var seen = Set<String>()
        return services.flatMap(\.allowedHostSuffixes)
            .map { $0.lowercased() }
            .filter { !refused.contains($0) && seen.insert($0).inserted }
    }

    /// Writes the list where a browser looks for it, when it has changed.
    /// Nothing without a bundle identifier (a bare `swift run`).
    static func publish(_ services: [StreamingService] = StreamingService.allCases) {
        guard let id = Bundle.main.bundleIdentifier,
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return }
        let folder = support.appendingPathComponent(id, isDirectory: true)
        let file = folder.appendingPathComponent("search-links.json")
        struct List: Codable, Equatable { var hosts: [String] }
        let list = List(hosts: hosts(in: services))
        if let data = try? Data(contentsOf: file), (try? JSONDecoder().decode(List.self, from: data)) == list { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(list) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? data.write(to: file, options: .atomic)
    }
}
