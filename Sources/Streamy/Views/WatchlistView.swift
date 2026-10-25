import AppKit
import SwiftUI

struct WatchlistView: View {
    let favorites: FavoritesStore
    let onOpen: (FavoriteItem) -> Void
    @State private var selection = Set<FavoriteItem.ID>()
    private let columns = [GridItem(.adaptive(minimum: 245), spacing: 16)]

    var body: some View {
        Group {
            if favorites.items.isEmpty {
                Text("Pages you save will appear here.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: columns, spacing: 16) {
                        ForEach(favorites.items) { item in card(item) }
                    }.padding(28)
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let error = favorites.lastError {
                Text(error).font(.caption).foregroundStyle(.red).padding(8)
            }
        }
        .navigationTitle("Watchlist")
    }

    private func card(_ item: FavoriteItem) -> some View {
        Button { onOpen(item) } label: {
            VStack(alignment: .leading, spacing: 14) {
                ContentArtwork(url: item.artwork, service: item.service).frame(height: 130).clipShape(.rect(cornerRadius: 8))
                HStack { ServiceBadge(service: item.service, size: 38); Spacer(); Image(systemName: "arrow.up.right").foregroundStyle(.tertiary) }
                Text(item.title).font(.headline).lineLimit(2).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    Text(item.service.displayName).font(.subheadline).foregroundStyle(item.service.accentColor)
                    Spacer()
                    Text(item.dateAdded, format: .relative(presentation: .named)).font(.caption).foregroundStyle(.secondary)
                }
            }.padding(18).frame(minHeight: 138).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Open", systemImage: "arrow.up.right") { onOpen(item) }
            Button("Copy Link", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.url.absoluteString, forType: .string)
            }
            Divider()
            Button("Remove", systemImage: "trash", role: .destructive) { favorites.remove(id: item.id) }
        }
    }
}
