#if canImport(AppKit)
import AppKit
typealias ServiceIcon = NSImage
#else
import UIKit
typealias ServiceIcon = UIImage
#endif
import SwiftUI
import Synchronization

/// A stable source identity. String coding preserves existing watchlists and history.
struct StreamingService: RawRepresentable, CaseIterable, Identifiable, Hashable, Codable, Sendable {
    let rawValue: String
    init?(rawValue: String) {
        guard !rawValue.isEmpty else { return nil }
        self.rawValue = rawValue
    }
    private init(_ value: String) { rawValue = value }
    static let netflix = Self("netflix")
    static let youtube = Self("youtube")
    static let sonyliv = Self("sonyliv")
    static let primevideo = Self("primevideo")
    static let zee5 = Self("zee5")
    static let jiohotstar = Self("jiohotstar")
    static let fancode = Self("fancode")
    static let builtIns: [Self] = [.netflix, .youtube, .sonyliv, .primevideo, .zee5, .jiohotstar, .fancode]
    static var allCases: [Self] { builtIns + SourceDefinition.load().filter { !$0.archived }.compactMap { Self(rawValue: $0.id) } }
    var id: String { rawValue }
    var isCustom: Bool { !Self.builtIns.contains(self) }
    var definition: SourceDefinition? { SourceDefinition.load().first { $0.id == rawValue } }

    init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    func encode(to encoder: Encoder) throws { var container = encoder.singleValueContainer(); try container.encode(rawValue) }

    var displayName: String {
        switch self {
        case .netflix: "Netflix"
        case .youtube: "YouTube"
        case .sonyliv: "SonyLIV"
        case .primevideo: "Prime Video"
        case .zee5: "ZEE5"
        case .jiohotstar: "JioHotstar"
        case .fancode: "FanCode"
        default: definition?.name ?? "Removed source"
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
        case .fancode: URL(string: "https://www.fancode.com")!
        default: definition?.url ?? URL(string: "about:blank")!
        }
    }
    var allowedHostSuffixes: [String] {
        switch self {
        case .netflix: ["netflix.com"]
        case .youtube: ["youtube.com", "youtu.be", "accounts.google.com"]
        case .sonyliv: ["sonyliv.com"]
        case .primevideo: ["primevideo.com", "amazon.com", "amazon.in", "amazon.co.uk"]
        case .zee5: ["zee5.com"]
        case .jiohotstar: ["hotstar.com", "jiohotstar.com"]
        case .fancode: ["fancode.com"]
        default: definition?.domains ?? []
        }
    }
    var symbolName: String { self == .youtube ? "play.rectangle.fill" : self == .fancode ? "sportscourt.fill" : "play.tv.fill" }
    var accentColor: Color {
        switch self {
        case .netflix, .youtube: .red
        case .sonyliv, .fancode: .orange
        case .primevideo: .cyan
        case .zee5: .purple
        case .jiohotstar: .indigo
        default: .secondary
        }
    }
    /// Decoded once per source; badges draw on every sidebar, Home, and search render.
    @MainActor var iconImage: ServiceIcon? {
        if let cached = Self.icons[rawValue] { return cached }
        let image = Bundle.main.url(forResource: rawValue, withExtension: "png", subdirectory: "ServiceIcons").flatMap { ServiceIcon(contentsOfFile: $0.path) }
        Self.icons[rawValue] = .some(image)
        return image
    }
    @MainActor private static var icons: [String: ServiceIcon?] = [:]
    func owns(host: String) -> Bool {
        let host = host.lowercased()
        return allowedHostSuffixes.contains { host == $0 || host.hasSuffix("." + $0) }
    }
    static func ordered(_ savedOrder: String) -> [Self] {
        let available = allCases
        var result: [Self] = []
        for raw in savedOrder.split(separator: ",") {
            if let service = Self(rawValue: String(raw)), available.contains(service), !result.contains(service) { result.append(service) }
        }
        return result + available.filter { !result.contains($0) }
    }
    func matchesCatalogProvider(_ name: String) -> Bool {
        let aliases: [String]
        switch self {
        case .jiohotstar: aliases = ["JioHotstar", "Hotstar", "Disney+ Hotstar"]
        case .primevideo: aliases = ["Amazon Prime Video", "Prime Video", "Amazon Prime Video with Ads"]
        default: aliases = [displayName] + (definition?.catalogNames ?? [])
        }
        func normalized(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        return aliases.contains { normalized($0) == normalized(name) }
    }
}

struct SourceDefinition: Codable, Identifiable, Sendable {
    var id: String
    var name: String
    var url: URL
    var domains: [String]
    var searchTemplate: String
    var catalogNames: [String]
    var archived = false
    static let storageKey = "customSources"
    /// Sources are read on nearly every render and video update; decode only when the stored data changes.
    private static let cache = Mutex<(data: Data?, sources: [SourceDefinition])>((nil, []))
    static func load() -> [Self] {
        let data = UserDefaults.standard.data(forKey: storageKey)
        return cache.withLock { cached in
            if cached.data == data { return cached.sources }
            let sources = data.flatMap { try? JSONDecoder().decode([Self].self, from: $0) } ?? []
            cached = (data, sources)
            return sources
        }
    }
    static func save(_ sources: [Self]) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(sources), forKey: storageKey)
    }
}
