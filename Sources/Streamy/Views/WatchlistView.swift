import SwiftUI

struct WatchlistView: View {
    let favorites: FavoritesStore
    let onOpen: (FavoriteItem) -> Void

    var body: some View {
        Group {
            if favorites.items.isEmpty {
                ContentUnavailableView(
                    "Your watchlist is empty",
                    systemImage: "bookmark",
                    description: Text("Press ⌘D on any page to save it here.")
                )
            } else {
                List(favorites.items) { item in
                    row(for: item)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let error = favorites.lastError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(8)
            }
        }
        .navigationTitle("Watchlist")
    }

    private func row(for item: FavoriteItem) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.headline)
                Text("\(item.service.displayName) · \(item.dateAdded.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Open") {
                onOpen(item)
            }
        }
        .contextMenu {
            Button("Open") {
                onOpen(item)
            }
            Button("Remove", role: .destructive) {
                favorites.remove(id: item.id)
            }
        }
    }
}
