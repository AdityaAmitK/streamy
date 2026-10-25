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
        do { try JSONEncoder().encode(updated).write(to: file, options: .atomic); items = updated; return nil }
        catch { return "Followed series could not be saved." }
    }
}
