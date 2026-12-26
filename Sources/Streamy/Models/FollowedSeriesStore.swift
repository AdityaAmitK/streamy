import Foundation
import Observation

/// Shared by all windows so following a series cannot overwrite another window's changes.
@MainActor @Observable
final class FollowedSeriesStore {
    private(set) var items: [CatalogTitle] = []
    private let file = FavoritesStore.defaultFileURL().deletingLastPathComponent().appendingPathComponent("followed-series.json")
    private var canPersist = true

    init() {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do { items = try JSONDecoder().decode([CatalogTitle].self, from: Data(contentsOf: file)) }
        catch { canPersist = false }
    }

    func toggle(_ title: CatalogTitle) -> String? {
        guard canPersist else { return "Followed series could not be read. Existing data has been kept." }
        var updated = items
        if updated.contains(where: { $0.key == title.key }) { updated.removeAll { $0.key == title.key } }
        else if updated.count < 20 { updated.append(title) }
        else { return "You can follow up to 20 series." }
        do {
            try JSONEncoder().encode(updated).write(to: file, options: .atomic)
            let added = updated.contains { $0.key == title.key }
            items = updated
            SyncChanges.report(syncType, saved: added ? [title.key] : [], deleted: added ? [] : [title.key])
            return nil
        }
        catch { return "Followed series could not be saved." }
    }
}

extension FollowedSeriesStore: SyncSource {
    var syncType: String { "FollowedSeries" }
    var syncIDs: [String] { items.map(\.key) }
    func syncPayload(for id: String) -> (data: Data, modified: Date)? {
        guard let title = items.first(where: { $0.key == id }), let data = try? JSONEncoder().encode(title) else { return nil }
        return (data, Date())
    }
    func applySyncPage(_ changes: [LibrarySyncChange]) -> Bool {
        guard canPersist else { return true }
        // Following has no edit history. A remote addition keeps an existing title with the same key.
        let decoder = JSONDecoder()
        var updated = items
        var keys = Set(updated.map(\.key))
        var changed = false
        for change in changes {
            if change.deleted {
                guard keys.remove(change.itemId) != nil else { continue }
                updated.removeAll { $0.key == change.itemId }
            } else {
                guard let title = try? decoder.decode(CatalogTitle.self, from: Data(change.data.utf8)),
                      keys.insert(title.key).inserted else { continue }
                updated.append(title)
            }
            changed = true
        }
        return !changed || write(updated)
    }
    func resetSynced() {
        canPersist = true
        write([])
    }
    @discardableResult
    private func write(_ updated: [CatalogTitle]) -> Bool {
        guard (try? JSONEncoder().encode(updated).write(to: file, options: .atomic)) != nil else { return false }
        items = updated
        return true
    }
}
