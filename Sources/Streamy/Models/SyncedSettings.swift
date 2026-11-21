import Foundation

/// Carries the settings that shape Home and Search, plus the TMDB and Movie of the Night credentials, between devices.
/// Window, sidebar and viewing settings stay on each device.
@MainActor
final class SyncedSettings: SyncSource {
    static let stringKeys = ["catalogCountry", "catalogLanguages", "discoveryFilter", "visibleServices", "serviceOrder", Onboarding.accountsKey]
    static let boolKeys = ["homeShowsSubscriptions", Onboarding.completedKey]
    static let credentialKeys = ["TMDB_TOKEN", "MOTN_API_KEY"]
    private static let modifiedKey = "syncedSettingsModified"
    private static let snapshotKey = "syncedSettingsSnapshot"

    /// Sorted keys, so identical settings always encode to identical bytes and never look like an edit.
    private static let encoder: JSONEncoder = { let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys; return encoder }()
    private var observers: [NSObjectProtocol] = []
    private var applying = false

    init() {
        let center = NotificationCenter.default
        for name in [UserDefaults.didChangeNotification, LocalCredentials.changed] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.noteLocalChange() }
            })
        }
        noteLocalChange()
    }

    private struct Snapshot: Codable, Equatable {
        var strings: [String: String] = [:]
        var bools: [String: Bool] = [:]
        var credentials: [String: String] = [:]
    }

    private func current() -> Snapshot {
        let defaults = UserDefaults.standard
        var snapshot = Snapshot()
        for key in Self.stringKeys { if let value = defaults.string(forKey: key) { snapshot.strings[key] = value } }
        for key in Self.boolKeys where defaults.object(forKey: key) != nil { snapshot.bools[key] = defaults.bool(forKey: key) }
        for key in Self.credentialKeys { if let value = LocalCredentials.get(key) { snapshot.credentials[key] = value } }
        return snapshot
    }

    /// Stamps a new modification date only when a synced value actually changed.
    private func noteLocalChange() {
        guard !applying, let data = try? Self.encoder.encode(current()) else { return }
        let defaults = UserDefaults.standard
        let previous = defaults.data(forKey: Self.snapshotKey)
        guard previous != data else { return }
        applying = true
        defaults.set(data, forKey: Self.snapshotKey)
        // The first snapshot on a device is not an edit, so a new device never overrides settings from iCloud.
        defaults.set(previous == nil ? Date.distantPast : Date(), forKey: Self.modifiedKey)
        applying = false
        SyncChanges.report(syncType, saved: ["settings"])
    }

    var syncType: String { "Settings" }
    var syncIDs: [String] { ["settings"] }
    func syncModified(for id: String) -> Date? { UserDefaults.standard.object(forKey: Self.modifiedKey) as? Date }
    func syncPayload(for id: String) -> (data: Data, modified: Date)? {
        guard let data = try? Self.encoder.encode(current()) else { return nil }
        return (data, syncModified(for: id) ?? .distantPast)
    }

    func applySynced(id: String, data: Data, modified: Date) {
        guard let remote = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }
        applying = true
        defer { applying = false }
        let defaults = UserDefaults.standard
        for (key, value) in remote.strings where Self.stringKeys.contains(key) { defaults.set(value, forKey: key) }
        for (key, value) in remote.bools where Self.boolKeys.contains(key) { defaults.set(value, forKey: key) }
        var credentialsChanged = false
        // Keys only ever arrive; a device that lacks one (a new iPhone, say) must never remove it elsewhere.
        for key in Self.credentialKeys {
            guard let value = remote.credentials[key], value != LocalCredentials.get(key) else { continue }
            try? LocalCredentials.set(key, value: value)
            credentialsChanged = true
        }
        if credentialsChanged { NotificationCenter.default.post(name: CatalogStore.credentialsChanged, object: nil) }
        let merged = current()
        defaults.set(try? Self.encoder.encode(merged), forKey: Self.snapshotKey)
        // When this device holds a key the other one lacked, send it back so every device ends up with it.
        let hasMissingKey = merged.credentials.keys.contains { remote.credentials[$0] == nil }
        defaults.set(hasMissingKey ? Date() : modified, forKey: Self.modifiedKey)
        if hasMissingKey {
            Task { @MainActor in SyncChanges.report(self.syncType, saved: ["settings"]) }
        }
    }

    /// Settings are never deleted remotely; a missing record just means nothing has synced yet.
    func applySyncedDeletion(id: String) {}
}
