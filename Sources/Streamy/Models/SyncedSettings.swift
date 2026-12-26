import Foundation

/// Carries the settings that shape Home and Search between the account's devices. Window, sidebar, viewing settings
/// and personal API keys stay on each device.
@MainActor
final class SyncedSettings: SyncSource {
    static let stringKeys = [
        "catalogCountry", "catalogLanguages", "discoveryFilter", "visibleServices", "serviceOrder",
        Onboarding.accountsKey,
    ]
    static let boolKeys = ["homeShowsSubscriptions", Onboarding.completedKey]
    private static let modifiedKey = "syncedSettingsModified"
    private static let snapshotKey = "syncedSettingsSnapshot"

    /// Sorted keys, so identical settings always encode to identical bytes and never look like an edit.
    private static let encoder: JSONEncoder = { let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys; return encoder }()
    private var observers: [NSObjectProtocol] = []
    private var applying = false

    init() {
        observers.append(NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteLocalChange() }
        })
        noteLocalChange()
    }

    private struct Snapshot: Codable, Equatable {
        var strings: [String: String] = [:]
        var bools: [String: Bool] = [:]
    }

    private func current() -> Snapshot {
        let defaults = UserDefaults.standard
        var snapshot = Snapshot()
        for key in Self.stringKeys { if let value = defaults.string(forKey: key) { snapshot.strings[key] = value } }
        for key in Self.boolKeys where defaults.object(forKey: key) != nil { snapshot.bools[key] = defaults.bool(forKey: key) }
        return snapshot
    }

    /// A saved snapshot reduced to the keys this version syncs, so a key that a later version drops never looks like an
    /// edit after updating (which would push this device's settings over newer ones on the account).
    private static func normalized(_ data: Data) -> Data {
        guard var snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else { return data }
        snapshot.strings = snapshot.strings.filter { stringKeys.contains($0.key) }
        snapshot.bools = snapshot.bools.filter { boolKeys.contains($0.key) }
        return (try? encoder.encode(snapshot)) ?? data
    }

    /// Stamps a new modification date only when a synced value actually changed.
    private func noteLocalChange() {
        guard !applying, let data = try? Self.encoder.encode(current()) else { return }
        let defaults = UserDefaults.standard
        let previous = defaults.data(forKey: Self.snapshotKey).map(Self.normalized)
        guard previous != data else { return }
        applying = true
        defaults.set(data, forKey: Self.snapshotKey)
        // The first snapshot on a device is not an edit, so a new device never overrides the account's settings.
        defaults.set(previous == nil ? Date.distantPast : Date(), forKey: Self.modifiedKey)
        applying = false
        if previous != nil { SyncChanges.report(syncType, saved: ["settings"]) }
    }

    var syncType: String { "Settings" }
    var syncIDs: [String] { ["settings"] }
    func syncModified(for id: String) -> Date? { UserDefaults.standard.object(forKey: Self.modifiedKey) as? Date }
    func syncPayload(for id: String) -> (data: Data, modified: Date)? {
        guard let data = try? Self.encoder.encode(current()) else { return nil }
        return (data, syncModified(for: id) ?? .distantPast)
    }

    func applySyncPage(_ changes: [LibrarySyncChange]) -> Bool {
        // The singleton settings row lives in preferences. Its tombstones have no effect.
        for change in changes where !change.deleted && change.shouldApply(over: syncModified(for: change.itemId)) {
            applySynced(data: Data(change.data.utf8), modified: change.modifiedDate)
        }
        return true
    }

    private func applySynced(data: Data, modified: Date) {
        guard let remote = try? JSONDecoder().decode(Snapshot.self, from: data) else { return }
        applying = true
        defer { applying = false }
        let defaults = UserDefaults.standard
        for key in Self.stringKeys {
            if let value = remote.strings[key] { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        for key in Self.boolKeys {
            if let value = remote.bools[key] { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
        defaults.set(try? Self.encoder.encode(current()), forKey: Self.snapshotKey)
        defaults.set(modified, forKey: Self.modifiedKey)
    }

    /// A different account signed in: its settings arrive from the account, and setup runs if it has none.
    func resetSynced() {
        applying = true
        defer { applying = false }
        let defaults = UserDefaults.standard
        for key in Self.stringKeys + Self.boolKeys { defaults.removeObject(forKey: key) }
        // An empty baseline that is older than anything on the account, so the account's settings win and the
        // first choice made here (in setup) counts as an edit and uploads.
        defaults.set(try? Self.encoder.encode(current()), forKey: Self.snapshotKey)
        defaults.set(Date.distantPast, forKey: Self.modifiedKey)
    }
}
