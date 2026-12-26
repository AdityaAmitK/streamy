import Foundation

/// Turns a provider's page title into the name of the film, show, or video, without site boilerplate.
enum PageTitle {
    /// The cleaned title, or nil when nothing specific is left (empty, or only a provider's name).
    static func clean(_ raw: String, service: StreamingService) -> String? {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // "(235) YouTube" → "YouTube": a leading unread-notification count.
        if value.utf8.first == UInt8(ascii: "("),
           let range = value.range(of: #"^\(\d+\+?\)\s*"#, options: .regularExpression) { value.removeSubrange(range) }
        value = strippingProviderSuffixes(value)
        // Video titles are written by people, so only provider catalog pages get the "Watch … Online" treatment.
        if service != .youtube {
            let stripped = value
            if value.lowercased().hasPrefix("watch ") { value = String(value.dropFirst(6)) }
            // "Scam 2003: The Telgi Story Web Series Online - All Episodes in Full HD on…" → "Scam 2003: The Telgi Story"
            // "… Episode no. 771 TV Series Online - SonyLIV" → "… Episode no. 771"
            for marker in [" Web Series Online", " Full Movie Online", " Movie Online", " TV Series Online", " Online on ", " Full Episode Online", " Online"] {
                if let range = value.range(of: marker, options: .caseInsensitive), range.lowerBound > value.startIndex {
                    value = String(value[..<range.lowerBound])
                }
            }
            if value != stripped { value = strippingProviderSuffixes(value) }
        }
        // Trailing hashtags ("… #ballondor #harrykane") are search tags, not part of the name.
        if value.utf8.contains(UInt8(ascii: "#")),
           let range = value.range(of: #"(\s+#[^\s#]+)+\s*$"#, options: .regularExpression), range.lowerBound > value.startIndex {
            value = String(value[..<range.lowerBound])
        }
        value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || isProviderName(value) ? nil : value
    }

    /// A readable title when the page itself gave none: the address's show or film slug, else a plain description.
    static func fallback(for url: URL, service: StreamingService) -> String {
        fromAddress(url)?.title ?? (service == .youtube ? "YouTube video" : "\(service.displayName) title")
    }

    /// Hotstar-style paths: /in/shows/loki/123/the-nexus-event/456/watch → "Loki", "The Nexus Event".
    static func fromAddress(_ url: URL) -> (title: String, detail: String?)? {
        let parts = url.pathComponents.filter { $0 != "/" && !$0.allSatisfy(\.isNumber) && $0.count > 2 }
        guard let kind = parts.firstIndex(where: { ["shows", "movies", "tv", "show", "movie", "sports"].contains($0) }) else { return nil }
        let slugs = parts[(kind + 1)...].filter { !["watch", "episode", "season"].contains($0) }
        guard let first = slugs.first else { return nil }
        func words(_ slug: String) -> String { slug.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ") }
        return (words(first), slugs.dropFirst().first.map(words))
    }

    private static let providerNames = StreamingService.allCases.map(\.displayName)
        + ["Hotstar", "Disney+ Hotstar", "Amazon Prime Video", "Amazon.in", "Amazon.com"]

    private static let providerSuffixes = providerNames.flatMap { name in
        [" - ", " | ", " – ", " on "].map { $0 + name }
    }
    private static let asciiProviderSuffixes = providerSuffixes
        .filter { $0.utf8.allSatisfy { $0 < 128 } }
        .map { $0.lowercased() }

    private static func isProviderName(_ value: String) -> Bool {
        providerNames.contains { $0.caseInsensitiveCompare(value) == .orderedSame }
    }

    /// Removes " - Netflix", " | JioHotstar", " on Prime Video" and similar, repeatedly ("… | Netflix - Netflix").
    private static func strippingProviderSuffixes(_ title: String) -> String {
        var value = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // Printable ASCII needs neither canonical matching nor Unicode case folding.
        if value.utf8.allSatisfy({ (32...126).contains($0) }) {
            var folded = value.lowercased()
            var changed = true
            while changed {
                changed = false
                for suffix in asciiProviderSuffixes where folded.hasSuffix(suffix) && folded.utf8.count > suffix.utf8.count {
                    value = String(value.dropLast(suffix.utf8.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    folded = value.lowercased()
                    changed = true
                }
            }
            return value
        }

        var changed = true
        while changed {
            changed = false
            for suffix in providerSuffixes {
                if let range = value.range(of: suffix, options: [.caseInsensitive, .anchored, .backwards]), range.lowerBound > value.startIndex {
                    value = String(value[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                }
            }
        }
        return value
    }
}
