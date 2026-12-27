import Darwin
import Foundation
import Observation
import WebKit

/// Shared AdGuard content blocker and scriptlet engine for WebKit (`ServiceWebController` on Mac
/// and `InAppPlayer` on iOS).
///
/// Pulls the consolidated AdGuard bundle (rules, redirect stubs, scriptlets) from the Streamy
/// backend (`GET /v1/adguard/bundle`) with `ETag` caching and falls back to bundled resources
/// offline. Compiles the rules into a native `WKContentRuleList` and injects scriptlets + the
/// Google IMA3 `<script>` interceptor at `.atDocumentStart`.
@MainActor
@Observable
final class AdGuardBlocker {
    static let shared = AdGuardBlocker()

    static let changed = Notification.Name("StreamyAdGuardChanged")

    private static let enabledKey = "adguard.enabled"
    private static let servicesKey = "adguard.services"
    private static let lastUpdatedKey = "adguard.lastUpdated"
    private static let ruleCountKey = "adguard.ruleCount"
    private static let rulesVersionKey = "adguard.rulesVersion"
    private static let bundleETagKey = "adguard.bundleETag"
    private static let currentRulesVersion = 5
    private static let ruleListIdentifier = "streamy-adguard-rules-v5"
    private static let refreshInterval: TimeInterval = 12 * 60 * 60

    private static var bundleEndpointURL: URL {
        let base = StreamyRelay.baseURL ?? URL(string: "https://streamy-api.adityakinjawadekar.com")!
        return base.appendingPathComponent("v1/adguard/bundle")
    }

    /// Services whose players hang or show ads unless Google IMA3 is redirected/stubbed.
    nonisolated static let defaultImaStubHosts = ["sonyliv.com", "zee5.com", "fancode.com"]

    /// Sources with ad rules written for their players. Blocking starts off everywhere else, where the generic
    /// domain rules have no ads to remove and can stop a player that waits on a blocked request.
    static let supportedServices: Set<StreamingService> = [.youtube, .sonyliv, .zee5, .jiohotstar, .fancode]

    private struct BundleFingerprint: Codable, Equatable, Sendable {
        let dev: Int32
        let ino: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int

        nonisolated static func capture(at url: URL) -> BundleFingerprint? {
            var st = stat()
            guard stat(url.path, &st) == 0 else { return nil }
            return BundleFingerprint(
                dev: st.st_dev,
                ino: st.st_ino,
                size: st.st_size,
                mtimeSec: st.st_mtimespec.tv_sec,
                mtimeNsec: st.st_mtimespec.tv_nsec
            )
        }
    }

    private struct StoredScripts: Codable, Sendable {
        let bundle: BundleFingerprint
        let scripts: CachedScripts
    }

    private struct CachedScripts: Codable, Sendable {
        let etag: String?
        let ruleCount: Int
        let scriptlets: String?
        let imaStub: String?
        let imaStubHosts: [String]
    }

    private struct ParsedBundle: Sendable {
        let scripts: CachedScripts
        let rulesJSON: String
    }

    /// The master switch. Sources also have their own; see `isEnabled(for:)`.
    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            NotificationCenter.default.post(name: Self.changed, object: nil)
            warmUp()
        }
    }

    /// The user's per-source choices, by service ID. Sources without one use `supportedServices`.
    private var serviceChoices: [String: Bool]

    func isSelected(_ service: StreamingService) -> Bool {
        serviceChoices[service.rawValue] ?? Self.supportedServices.contains(service)
    }

    /// Whether ads are blocked in this source's player.
    func isEnabled(for service: StreamingService) -> Bool { isEnabled && isSelected(service) }

    func setSelected(_ selected: Bool, for service: StreamingService) {
        guard selected != isSelected(service) else { return }
        serviceChoices[service.rawValue] = selected
        UserDefaults.standard.set(serviceChoices, forKey: Self.servicesKey)
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    private(set) var lastUpdated: Date?
    private(set) var ruleCount: Int
    private(set) var isUpdating = false
    private(set) var lastError: String?

    @ObservationIgnored private var cachedScripts: CachedScripts?
    @ObservationIgnored private var compiledRuleList: WKContentRuleList?
    @ObservationIgnored private var compileTask: Task<WKContentRuleList?, Never>?
    @ObservationIgnored private var updateTask: Task<Void, Never>?
    @ObservationIgnored private var rulesGeneration = 0

    private init() {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: Self.enabledKey) == nil {
            self.isEnabled = true
        } else {
            self.isEnabled = defaults.bool(forKey: Self.enabledKey)
        }
        self.serviceChoices = defaults.dictionary(forKey: Self.servicesKey) as? [String: Bool] ?? [:]
        self.lastUpdated = defaults.object(forKey: Self.lastUpdatedKey) as? Date
        self.ruleCount = defaults.integer(forKey: Self.ruleCountKey)

        if defaults.integer(forKey: Self.rulesVersionKey) != Self.currentRulesVersion {
            // Clear stale cached rules/bundle from an earlier schema version.
            if let legacy = Self.legacyCachedRulesFileURL { try? FileManager.default.removeItem(at: legacy) }
            if let bundleURL = Self.cachedBundleFileURL { try? FileManager.default.removeItem(at: bundleURL) }
            if let scriptsURL = Self.cachedScriptsFileURL { try? FileManager.default.removeItem(at: scriptsURL) }
            self.lastUpdated = nil
            self.ruleCount = 0
            defaults.removeObject(forKey: Self.lastUpdatedKey)
            defaults.removeObject(forKey: Self.ruleCountKey)
            defaults.removeObject(forKey: Self.bundleETagKey)
            defaults.set(Self.currentRulesVersion, forKey: Self.rulesVersionKey)
        } else if let scripts = Self.loadCachedScripts() {
            self.cachedScripts = scripts
        } else if let bundleURL = Self.cachedBundleFileURL,
                  let fpBefore = BundleFingerprint.capture(at: bundleURL),
                  let data = try? Data(contentsOf: bundleURL),
                  let parsed = Self.parseBundle(data: data) {
            self.cachedScripts = parsed.scripts
            if BundleFingerprint.capture(at: bundleURL) == fpBefore {
                Self.saveCachedScripts(parsed.scripts, for: fpBefore)
            }
        }
    }

    /// Ensures the rule list is compiled and refreshes the backend AdGuard bundle if stale.
    func warmUp() {
        guard isEnabled else { return }
        _ = ensureRuleList()
        if let lastUpdated, Date().timeIntervalSince(lastUpdated) < Self.refreshInterval { return }
        Task { await updateFilters() }
    }

    /// Attaches AdGuard content rules and scriptlets to a source's `WKWebView`, if blocking is on for that source.
    /// Safe to call right after `WKWebView` creation on both macOS and iOS.
    @discardableResult
    func attach(to webView: WKWebView, for service: StreamingService) -> Task<Void, Never>? {
        guard isEnabled(for: service) else { return nil }
        let controller = webView.configuration.userContentController

        if let scriptletSource = cachedScripts?.scriptlets ?? Self.loadBundledScriptletsSource() {
            controller.addUserScript(WKUserScript(
                source: scriptletSource,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false,
                in: .page
            ))
        }

        if let imaStubSource = cachedScripts?.imaStub ?? Self.loadBundledIMAStubSource() {
            let hosts = cachedScripts?.imaStubHosts.isEmpty == false ? cachedScripts!.imaStubHosts : Self.defaultImaStubHosts
            let hostChecks = hosts
                .map { "h === '\($0)' || h.endsWith('.\($0)')" }
                .joined(separator: " || ")
            let guarded = Self.buildIMAInterceptorScript(hostChecks: hostChecks, imaStubSource: imaStubSource)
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

        let initialTask = ensureRuleList()
        return Task { @MainActor [weak webView] in
            var task = initialTask
            while true {
                if let list = await task.value {
                    guard let webView, self.isEnabled(for: service) else { return }
                    webView.configuration.userContentController.add(self.compiledRuleList ?? list)
                    return
                }
                if let existing = self.compiledRuleList {
                    guard let webView, self.isEnabled(for: service) else { return }
                    webView.configuration.userContentController.add(existing)
                    return
                }
                guard let next = self.compileTask, next != task else { return }
                task = next
            }
        }
    }

    /// Fetches the consolidated AdGuard bundle from the Streamy backend, caches it to
    /// Application Support, and recompiles WebKit's `WKContentRuleList`.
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

            var req = URLRequest(url: Self.bundleEndpointURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            req.setValue("Streamy/1.0", forHTTPHeaderField: "User-Agent")
            if let etag = UserDefaults.standard.string(forKey: Self.bundleETagKey), !etag.isEmpty {
                req.setValue(etag, forHTTPHeaderField: "If-None-Match")
            }

            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                guard let http = response as? HTTPURLResponse else {
                    self.lastError = "Unexpected response from Streamy backend."
                    return
                }
                if http.statusCode == 304 {
                    self.lastUpdated = Date()
                    UserDefaults.standard.set(self.lastUpdated, forKey: Self.lastUpdatedKey)
                    return
                }
                guard (200..<300).contains(http.statusCode) else {
                    self.lastError = "Backend returned HTTP \(http.statusCode)."
                    return
                }

                let parsed = await Task.detached(priority: .utility) {
                    Self.parseBundle(data: data)
                }.value
                guard let parsed else {
                    self.lastError = "Invalid AdGuard bundle from backend."
                    return
                }

                if let fp = try Self.saveCachedBundleData(data) {
                    Self.saveCachedScripts(parsed.scripts, for: fp)
                } else {
                    Self.removeCachedScripts()
                }
                let responseETag = parsed.scripts.etag ?? http.value(forHTTPHeaderField: "ETag")

                // Invalidate any older warm-up compile and chain the refreshed compile after it
                // so a WebView awaiting `compileTask` never sees a gap without rules.
                self.rulesGeneration += 1
                let compileGeneration = self.rulesGeneration
                let previousCompile = self.compileTask
                let compileB = Task<WKContentRuleList?, Never> { @MainActor in
                    if let previousCompile {
                        _ = await previousCompile.value
                    }
                    do {
                        if let list = try await WKContentRuleListStore.default().compileContentRuleList(
                            forIdentifier: Self.ruleListIdentifier,
                            encodedContentRuleList: parsed.rulesJSON
                        ) {
                            self.cachedScripts = parsed.scripts
                            self.compiledRuleList = list
                            self.ruleCount = parsed.scripts.ruleCount
                            self.lastUpdated = Date()
                            UserDefaults.standard.set(self.lastUpdated, forKey: Self.lastUpdatedKey)
                            UserDefaults.standard.set(parsed.scripts.ruleCount, forKey: Self.ruleCountKey)
                            if let responseETag {
                                UserDefaults.standard.set(responseETag, forKey: Self.bundleETagKey)
                            }
                            NotificationCenter.default.post(name: Self.changed, object: nil)
                            return list
                        }
                    } catch {
                        self.lastError = error.localizedDescription
                        // Fall back to curated bundled rules so ad blocking never silently drops to 0 rules.
                        if let bundled = Self.loadBundledRulesJSON(),
                           let fallbackList = try? await WKContentRuleListStore.default().compileContentRuleList(
                            forIdentifier: Self.ruleListIdentifier,
                            encodedContentRuleList: bundled
                           ) {
                            self.compiledRuleList = fallbackList
                            NotificationCenter.default.post(name: Self.changed, object: nil)
                            return fallbackList
                        }
                    }
                    if self.rulesGeneration == compileGeneration {
                        self.compileTask = nil
                    }
                    return self.compiledRuleList
                }
                self.compileTask = compileB
                _ = await compileB.value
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
        let generation = rulesGeneration
        let task = Task<WKContentRuleList?, Never> { @MainActor in
            if let existing = self.compiledRuleList { return existing }
            if let existing = try? await WKContentRuleListStore.default().contentRuleList(forIdentifier: Self.ruleListIdentifier) {
                if self.rulesGeneration == generation || self.compiledRuleList == nil {
                    self.compiledRuleList = existing
                }
                return self.compiledRuleList ?? existing
            }
            guard self.rulesGeneration == generation else { return self.compiledRuleList }
            let cachedURL = Self.cachedBundleFileURL
            let cachedResult: (parsed: ParsedBundle, fingerprint: BundleFingerprint?)? = await Task.detached(priority: .userInitiated) {
                guard let cachedURL else { return nil }
                let fpBefore = BundleFingerprint.capture(at: cachedURL)
                guard let data = try? Data(contentsOf: cachedURL), let parsed = Self.parseBundle(data: data) else { return nil }
                let fpAfter = BundleFingerprint.capture(at: cachedURL)
                let stableFP = (fpBefore != nil && fpBefore == fpAfter) ? fpBefore : nil
                return (parsed, stableFP)
            }.value
            guard self.rulesGeneration == generation else { return self.compiledRuleList }
            if let cachedResult, self.cachedScripts == nil {
                self.cachedScripts = cachedResult.parsed.scripts
                if let fp = cachedResult.fingerprint {
                    Self.saveCachedScripts(cachedResult.parsed.scripts, for: fp)
                }
            }
            let json = cachedResult?.parsed.rulesJSON ?? Self.loadBundledRulesJSON()
            guard let json else {
                if self.rulesGeneration == generation { self.compileTask = nil }
                return self.compiledRuleList
            }
            do {
                if let list = try await WKContentRuleListStore.default().compileContentRuleList(
                    forIdentifier: Self.ruleListIdentifier,
                    encodedContentRuleList: json
                ) {
                    if self.rulesGeneration == generation {
                        self.compiledRuleList = list
                        if self.ruleCount == 0,
                           let data = json.data(using: .utf8),
                           let arr = try? JSONSerialization.jsonObject(with: data) as? [Any] {
                            self.ruleCount = arr.count
                            UserDefaults.standard.set(arr.count, forKey: Self.ruleCountKey)
                        }
                        return list
                    }
                    if self.compiledRuleList == nil {
                        self.compiledRuleList = list
                    }
                    return self.compiledRuleList ?? list
                }
            } catch {
                guard self.rulesGeneration == generation else { return self.compiledRuleList }
                self.lastError = error.localizedDescription
                if let bundled = Self.loadBundledRulesJSON(), bundled != json,
                   let fallbackList = try? await WKContentRuleListStore.default().compileContentRuleList(
                    forIdentifier: Self.ruleListIdentifier,
                    encodedContentRuleList: bundled
                   ) {
                    if self.rulesGeneration == generation || self.compiledRuleList == nil {
                        self.compiledRuleList = fallbackList
                    }
                    return self.compiledRuleList ?? fallbackList
                }
            }
            // Let the next player try again instead of remembering the failure until relaunch.
            if self.rulesGeneration == generation { self.compileTask = nil }
            return self.compiledRuleList
        }
        compileTask = task
        return task
    }

    // MARK: - Bundle Parsing & Cache I/O

    private nonisolated static func parseBundle(data: Data) -> ParsedBundle? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rules = root["rules"] as? [[String: Any]],
              !rules.isEmpty,
              let rulesData = try? JSONSerialization.data(withJSONObject: rules, options: []),
              let rulesJSON = String(data: rulesData, encoding: .utf8) else {
            return nil
        }
        let etag = root["etag"] as? String
        let scriptlets = (root["scriptlets"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let imaStub = (root["imaStub"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let hosts = (root["imaStubHosts"] as? [String])?.filter { !$0.isEmpty } ?? defaultImaStubHosts
        let scripts = CachedScripts(
            etag: etag,
            ruleCount: rules.count,
            scriptlets: scriptlets,
            imaStub: imaStub,
            imaStubHosts: hosts
        )
        return ParsedBundle(scripts: scripts, rulesJSON: rulesJSON)
    }

    private static var legacyCachedRulesFileURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Streamy", isDirectory: true)
            .appendingPathComponent("adguard-rules.json")
    }

    static var cachedBundleFileURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Streamy", isDirectory: true)
            .appendingPathComponent("adguard-bundle.json")
    }

    private static var cachedScriptsFileURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Streamy", isDirectory: true)
            .appendingPathComponent("adguard-scripts.json")
    }

    private static func loadCachedScripts() -> CachedScripts? {
        guard let bundleURL = cachedBundleFileURL,
              let currentBundle = BundleFingerprint.capture(at: bundleURL),
              let scriptsURL = cachedScriptsFileURL,
              let data = try? Data(contentsOf: scriptsURL),
              let stored = try? JSONDecoder().decode(StoredScripts.self, from: data),
              stored.bundle == currentBundle else {
            return nil
        }
        return stored.scripts
    }

    @discardableResult
    private static func saveCachedBundleData(_ data: Data) throws -> BundleFingerprint? {
        guard let url = cachedBundleFileURL else { return nil }
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tempURL = dir.appendingPathComponent(".adguard-bundle-\(UUID().uuidString).tmp")
        var renamed = false
        defer {
            if !renamed {
                try? FileManager.default.removeItem(at: tempURL)
            }
        }
        try data.write(to: tempURL)
        let fp = BundleFingerprint.capture(at: tempURL)
        guard Darwin.rename(tempURL.path, url.path) == 0 else {
            let err = POSIXErrorCode(rawValue: errno) ?? .EIO
            throw POSIXError(err)
        }
        renamed = true
        return fp
    }

    private static func saveCachedScripts(_ scripts: CachedScripts, for bundle: BundleFingerprint) {
        guard let url = cachedScriptsFileURL else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(StoredScripts(bundle: bundle, scripts: scripts))
            try data.write(to: url, options: .atomic)
        } catch {
            removeCachedScripts()
        }
    }

    private static func removeCachedScripts() {
        guard let url = cachedScriptsFileURL else { return }
        try? FileManager.default.removeItem(at: url)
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

    private static func loadBundledScriptletsSource() -> String? {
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

    private static func loadBundledIMAStubSource() -> String? {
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

    /// Intercepts `<script src="...ima3.js|gpt.js">` insertion on OTT hosts so
    /// WebKit's `WKContentRuleList` block never triggers `script.onerror` and real `ima3.js`
    /// can never overwrite our stub.
    private static func buildIMAInterceptorScript(hostChecks: String, imaStubSource: String) -> String {
        return """
        (() => {
          const h = (location.hostname || '').toLowerCase();
          if (!(\(hostChecks))) return;
          if (window.__streamyImaInterceptor) return;
          window.__streamyImaInterceptor = true;

          let imaInitialized = false;
          function installImaStub() {
            if (imaInitialized) return;
            imaInitialized = true;
            try {
        \(imaStubSource)
            } catch (_) {}
            try {
              if (window.google && window.google.ima) {
                const lockedIma = window.google.ima;
                Object.defineProperty(window.google, 'ima', {
                  configurable: false,
                  enumerable: true,
                  get() { return lockedIma; },
                  set() {}
                });
              }
            } catch (_) {}
          }

          function installGptStub() {
            const g = window.googletag = window.googletag || {};
            g.cmd = g.cmd || [];
            g.apiReady = true;
            const slot = { addService() { return this; }, setTargeting() { return this; }, defineSizeMapping() { return this; }, setCollapseEmptyDiv() { return this; } };
            const pubads = { enableSingleRequest() {}, collapseEmptyDivs() {}, addEventListener() {}, removeEventListener() {}, setTargeting() {}, clearTargeting() {}, refresh() {}, disableInitialLoad() {}, setCentering() {} };
            g.pubads = g.pubads || (() => pubads);
            g.defineSlot = g.defineSlot || (() => slot);
            g.defineOutOfPageSlot = g.defineOutOfPageSlot || (() => slot);
            g.enableServices = g.enableServices || (() => {});
            g.display = g.display || (() => {});
            g.destroySlots = g.destroySlots || (() => true);
            while (g.cmd.length) { const fn = g.cmd.shift(); if (typeof fn === 'function') { try { fn(); } catch (_) {} } }
            g.cmd.push = (fn) => { if (typeof fn === 'function') { try { fn(); } catch (_) {} } return 0; };
          }

          const IMA_RE = /^https?:\\/\\/imasdk\\.googleapis\\.com\\/js\\/sdkloader\\/ima3\\.js(\\?.*)?$/i;
          const GPT_RE = /^https?:\\/\\/(securepubads\\.g\\.doubleclick\\.net|www\\.googletagservices\\.com)\\/tag\\/js\\/gpt\\.js(\\?.*)?$/i;

          function interceptScriptNode(node) {
            if (!node || node.tagName !== 'SCRIPT') return false;
            const src = node.getAttribute?.('src') || node.src || '';
            if (!src) return false;
            const isIma = IMA_RE.test(src);
            const isGpt = !isIma && GPT_RE.test(src);
            if (!isIma && !isGpt) return false;

            try { node.removeAttribute('src'); } catch (_) {}
            node.setAttribute('data-streamy-redirected', src);
            queueMicrotask(() => {
              if (isIma) installImaStub();
              else if (isGpt) installGptStub();
              try { node.dispatchEvent(new Event('load')); } catch (_) {}
              if (typeof node.onload === 'function') {
                try { node.onload(new Event('load')); } catch (_) {}
              }
            });
            return true;
          }

          const origAppendChild = Node.prototype.appendChild;
          Node.prototype.appendChild = function(child) {
            interceptScriptNode(child);
            return origAppendChild.call(this, child);
          };

          const origInsertBefore = Node.prototype.insertBefore;
          Node.prototype.insertBefore = function(child, ref) {
            interceptScriptNode(child);
            return origInsertBefore.call(this, child, ref);
          };

          if (Element.prototype.append) {
            const origAppend = Element.prototype.append;
            Element.prototype.append = function(...nodes) {
              for (const n of nodes) interceptScriptNode(n);
              return origAppend.apply(this, nodes);
            };
          }

          // Also install the stub early so players checking window.google.ima synchronously succeed.
          installImaStub();
        })();
        """
    }
}
