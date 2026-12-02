import Foundation
import Observation
import WebKit

/// Shared AdGuard content blocker and scriptlet engine for WebKit (`ServiceWebController` on Mac
/// and `InAppPlayer` on iOS).
///
/// Loads the bundled AdGuard baseline rules (`Resources/AdGuard/adguard-rules.json`), can refresh
/// domain-blocking rules from AdGuard's official Safari-optimized filter lists, compiles them into
/// a native `WKContentRuleList`, and injects AdGuard scriptlets + the Google IMA3 redirect stub.
@MainActor
@Observable
final class AdGuardBlocker {
    static let shared = AdGuardBlocker()

    static let changed = Notification.Name("StreamyAdGuardChanged")

    private static let enabledKey = "adguard.enabled"
    private static let lastUpdatedKey = "adguard.lastUpdated"
    private static let ruleCountKey = "adguard.ruleCount"
    private static let rulesVersionKey = "adguard.rulesVersion"
    private static let currentRulesVersion = 2
    private static let ruleListIdentifier = "streamy-adguard-rules-v2"
    private static let refreshInterval: TimeInterval = 24 * 60 * 60
    private nonisolated static let maxDynamicDomainRules = 25_000

    /// Official AdGuard Safari-optimized ad filter lists (Base + Mobile Ads).
    /// Intentionally excludes Tracking Protection (`3_optimized.txt`) because broad telemetry blocks
    /// without full `@@` exception support can break OTT OTP/login flows (e.g. SonyLIV).
    private static let filterListURLs: [URL] = [
        URL(string: "https://filters.adtidy.org/extension/safari/filters/2_optimized.txt")!,
        URL(string: "https://filters.adtidy.org/extension/safari/filters/11_optimized.txt")!,
    ]

    /// Core playback, DRM, CDN, and sign-in/OTP hosts that dynamic filter updates must never block.
    private nonisolated static let protectedHosts: Set<String> = [
        "netflix.com", "nflxvideo.net", "nflxso.net", "nflxext.com",
        "youtube.com", "youtu.be", "googlevideo.com", "ytimg.com", "ggpht.com", "accounts.google.com",
        "sonyliv.com", "sonypictures.com", "sliv.in", "wzrkt.com", "clevertap.com",
        "zee5.com", "fancode.com", "hotstar.com", "jiohotstar.com",
        "primevideo.com", "amazon.com", "amazon.in", "amazon.co.uk", "amazonvideo.com", "pv-cdn.net", "aiv-cdn.net", "aiv-delivery.net", "media-amazon.com", "ssl-images-amazon.com",
        "akamaized.net", "cloudfront.net", "fastly.net", "apple.com", "icloud.com",
        "recaptcha.net", "gstatic.com", "googleapis.com", "firebaseio.com",
    ]

    /// Services whose players hang if Google IMA is blocked without AdGuard's IMA3 redirect stub.
    static let imaStubHosts = ["sonyliv.com", "zee5.com", "fancode.com"]

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            NotificationCenter.default.post(name: Self.changed, object: nil)
        }
    }

    private(set) var lastUpdated: Date?
    private(set) var ruleCount: Int
    private(set) var isUpdating = false
    private(set) var lastError: String?

    @ObservationIgnored private var compiledRuleList: WKContentRuleList?
    @ObservationIgnored private var compileTask: Task<WKContentRuleList?, Never>?
    @ObservationIgnored private var updateTask: Task<Void, Never>?

    private init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.enabledKey) == nil {
            self.isEnabled = true
        } else {
            self.isEnabled = defaults.bool(forKey: Self.enabledKey)
        }
        self.lastUpdated = defaults.object(forKey: Self.lastUpdatedKey) as? Date
        self.ruleCount = defaults.integer(forKey: Self.ruleCountKey)
        if defaults.integer(forKey: Self.rulesVersionKey) != Self.currentRulesVersion {
            // Clear stale cached rules from an earlier schema/filter-list version.
            if let url = Self.cachedRulesFileURL { try? FileManager.default.removeItem(at: url) }
            self.lastUpdated = nil
            self.ruleCount = 0
            defaults.removeObject(forKey: Self.lastUpdatedKey)
            defaults.removeObject(forKey: Self.ruleCountKey)
            defaults.set(Self.currentRulesVersion, forKey: Self.rulesVersionKey)
        }
    }

    /// Ensures the rule list is compiled and refreshes AdGuard filters in the background if stale.
    func warmUp() {
        guard isEnabled else { return }
        _ = ensureRuleList()
        if let lastUpdated, Date().timeIntervalSince(lastUpdated) < Self.refreshInterval { return }
        Task { await updateFilters() }
    }

    /// Attaches AdGuard content rules and scriptlets to a player `WKWebView`.
    /// Safe to call right after `WKWebView` creation on both macOS and iOS.
    @discardableResult
    func attach(to webView: WKWebView) -> Task<Void, Never>? {
        guard isEnabled else { return nil }
        let controller = webView.configuration.userContentController

        if let scriptletSource = Self.loadScriptletsSource() {
            controller.addUserScript(WKUserScript(
                source: scriptletSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page
            ))
        }

        if let imaStubSource = Self.loadIMAStubSource() {
            let hostChecks = Self.imaStubHosts
                .map { "h === '\($0)' || h.endsWith('.\($0)')" }
                .joined(separator: " || ")
            let guarded = "(() => { const h = (location.hostname || '').toLowerCase(); if (\(hostChecks)) {\n\(imaStubSource)\n} })();"
            controller.addUserScript(WKUserScript(
                source: guarded,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page
            ))
        }

        if let existing = compiledRuleList {
            controller.add(existing)
            return nil
        }

        let task = ensureRuleList()
        return Task { @MainActor [weak webView] in
            guard let list = await task.value, let webView, self.isEnabled else { return }
            webView.configuration.userContentController.add(list)
        }
    }

    /// Downloads AdGuard's official Safari-optimized filter lists, merges them with the bundled
    /// streaming rules, caches the compiled JSON to Application Support, and recompiles WebKit's list.
    func updateFilters() async {
        if let existing = updateTask {
            await existing.value
            return
        }
        isUpdating = true
        lastError = nil

        let task = Task { @MainActor in
            defer {
                self.isUpdating = false
                self.updateTask = nil
            }
            let baseJSON = Self.loadBundledRulesJSON() ?? "[]"
            let fetchedTexts = await Self.fetchOfficialFilterLists()
            guard !fetchedTexts.isEmpty else {
                self.lastError = "Could not reach AdGuard filter servers."
                return
            }

            let merged = await Task.detached(priority: .utility) {
                Self.buildMergedRulesJSON(baseJSON: baseJSON, filterTexts: fetchedTexts)
            }.value

            guard let merged else {
                self.lastError = "Failed to build AdGuard rules."
                return
            }

            do {
                try Self.saveCachedRulesJSON(merged.json)
                if let list = try await WKContentRuleListStore.default().compileContentRuleList(
                    forIdentifier: Self.ruleListIdentifier,
                    encodedContentRuleList: merged.json
                ) {
                    self.compiledRuleList = list
                    self.ruleCount = merged.count
                    self.lastUpdated = Date()
                    UserDefaults.standard.set(self.lastUpdated, forKey: Self.lastUpdatedKey)
                    UserDefaults.standard.set(merged.count, forKey: Self.ruleCountKey)
                    NotificationCenter.default.post(name: Self.changed, object: nil)
                }
            } catch {
                self.lastError = error.localizedDescription
            }
        }
        updateTask = task
        await task.value
    }

    // MARK: - Compilation

    private func ensureRuleList() -> Task<WKContentRuleList?, Never> {
        if let existing = compileTask { return existing }
        let task = Task<WKContentRuleList?, Never> { @MainActor in
            if let existing = try? await WKContentRuleListStore.default().contentRuleList(forIdentifier: Self.ruleListIdentifier) {
                self.compiledRuleList = existing
                return existing
            }
            let json = Self.loadCachedRulesJSON() ?? Self.loadBundledRulesJSON()
            guard let json else { return nil }
            do {
                if let list = try await WKContentRuleListStore.default().compileContentRuleList(
                    forIdentifier: Self.ruleListIdentifier,
                    encodedContentRuleList: json
                ) {
                    self.compiledRuleList = list
                    if self.ruleCount == 0,
                       let data = json.data(using: .utf8),
                       let arr = try? JSONSerialization.jsonObject(with: data) as? [Any] {
                        self.ruleCount = arr.count
                        UserDefaults.standard.set(arr.count, forKey: Self.ruleCountKey)
                    }
                    return list
                }
            } catch {
                self.lastError = error.localizedDescription
            }
            return nil
        }
        compileTask = task
        return task
    }

    // MARK: - Resource & Cache I/O

    static var cachedRulesFileURL: URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("Streamy", isDirectory: true)
            .appendingPathComponent("adguard-rules.json")
    }

    private static func loadCachedRulesJSON() -> String? {
        guard let url = cachedRulesFileURL else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private static func saveCachedRulesJSON(_ json: String) throws {
        guard let url = cachedRulesFileURL else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try json.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func loadBundledRulesJSON() -> String? {
        if let url = Bundle.main.url(forResource: "adguard-rules", withExtension: "json", subdirectory: "AdGuard"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        if let url = Bundle.main.url(forResource: "adguard-rules", withExtension: "json"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        return nil
    }

    private static func loadScriptletsSource() -> String? {
        if let url = Bundle.main.url(forResource: "adguard-scriptlets", withExtension: "js", subdirectory: "AdGuard"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        if let url = Bundle.main.url(forResource: "adguard-scriptlets", withExtension: "js"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        return nil
    }

    private static func loadIMAStubSource() -> String? {
        if let url = Bundle.main.url(forResource: "google-ima3", withExtension: "js", subdirectory: "SonyLIV"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        if let url = Bundle.main.url(forResource: "google-ima3", withExtension: "js", subdirectory: "AdGuard"),
           let text = try? String(contentsOf: url, encoding: .utf8) {
            return text
        }
        return nil
    }

    // MARK: - AdGuard Filter Parsing

    private static func fetchOfficialFilterLists() async -> [String] {
        await withTaskGroup(of: String?.self, returning: [String].self) { group in
            for url in filterListURLs {
                group.addTask {
                    var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
                    req.setValue("Streamy/1.0", forHTTPHeaderField: "User-Agent")
                    guard let (data, response) = try? await URLSession.shared.data(for: req),
                          let http = response as? HTTPURLResponse,
                          (200..<300).contains(http.statusCode),
                          let text = String(data: data, encoding: .utf8) else {
                        return nil
                    }
                    return text
                }
            }
            var results: [String] = []
            for await text in group {
                if let text, !text.isEmpty { results.append(text) }
            }
            return results
        }
    }

    /// Converts simple AdGuard domain rules (`||domain.com^` and `||domain.com^$third-party`)
    /// into Safari Content Blocker JSON rules and merges them with the bundled baseline rules.
    private nonisolated static func buildMergedRulesJSON(baseJSON: String, filterTexts: [String]) -> (json: String, count: Int)? {
        guard let baseData = baseJSON.data(using: .utf8),
              let baseRules = (try? JSONSerialization.jsonObject(with: baseData)) as? [[String: Any]] else {
            return nil
        }

        // Split trailing ignore-previous-rules entries so they always stay at the end.
        let allowRules = baseRules.filter { ($0["action"] as? [String: Any])?["type"] as? String == "ignore-previous-rules" }
        let blockRules = baseRules.filter { ($0["action"] as? [String: Any])?["type"] as? String != "ignore-previous-rules" }

        var seenDomains = Set<String>()
        var exceptionDomains = Set<String>()
        for text in filterTexts {
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("@@||") else { continue }
                let body = line.dropFirst(4)
                guard let caret = body.firstIndex(of: "^") else { continue }
                exceptionDomains.insert(String(body[..<caret]).lowercased())
            }
        }

        var dynamicRules: [[String: Any]] = []
        dynamicRules.reserveCapacity(16_384)

        for text in filterTexts {
            for rawLine in text.split(whereSeparator: \.isNewline) {
                guard dynamicRules.count < maxDynamicDomainRules else { break }
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("||") else { continue }
                let body = line.dropFirst(2)
                guard let caret = body.firstIndex(of: "^") else { continue }
                let domain = String(body[..<caret]).lowercased()
                let suffix = body[body.index(after: caret)...]

                // Only accept plain domain rules or simple $third-party rules to stay 100% WebKit-valid.
                guard suffix.isEmpty || suffix == "$third-party" || suffix == "$all" else { continue }
                guard isValidFilterDomain(domain), !isProtected(domain: domain), !exceptionDomains.contains(domain) else { continue }
                guard seenDomains.insert(domain).inserted else { continue }

                let escaped = domain.replacingOccurrences(of: ".", with: "\\.")
                var trigger: [String: Any] = [
                    "url-filter": "^https?://([a-z0-9-]+\\.)?\(escaped)(/|$)",
                ]
                if suffix != "$all" {
                    trigger["load-type"] = ["third-party"]
                }
                dynamicRules.append([
                    "trigger": trigger,
                    "action": ["type": "block"],
                ])
            }
        }

        let merged = blockRules + dynamicRules + allowRules
        guard let encoded = try? JSONSerialization.data(withJSONObject: merged, options: []),
              let json = String(data: encoded, encoding: .utf8) else {
            return nil
        }
        return (json, merged.count)
    }

    private nonisolated static func isValidFilterDomain(_ domain: String) -> Bool {
        guard domain.count >= 4, domain.count <= 253, domain.contains(".") else { return false }
        for scalar in domain.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || v == 45 || v == 46
            if !ok { return false }
        }
        return !domain.hasPrefix(".") && !domain.hasSuffix(".") && !domain.hasPrefix("-") && !domain.contains("..")
    }

    private nonisolated static func isProtected(domain: String) -> Bool {
        for host in protectedHosts {
            if domain == host || domain.hasSuffix(".\(host)") { return true }
        }
        return false
    }
}
