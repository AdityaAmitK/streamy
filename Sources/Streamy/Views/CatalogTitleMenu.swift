import SwiftUI

/// A short confirmation shown after a context-menu action on a catalog poster.
struct CatalogNotice: Equatable {
    let text: String
    var isConfirmation = true
}

/// Right-click actions for a catalog poster, so a title can be saved without opening its details.
struct CatalogTitleMenu: View {
    let title: CatalogTitle
    let catalog: CatalogStore
    let store: WebViewStore
    let favorites: FavoritesStore
    let country: String
    let onOpen: () -> Void
    let onNotice: (CatalogNotice) -> Void

    private var saved: [FavoriteItem] { favorites.items.filter { $0.title == title.displayTitle } }
    /// Sources the catalog already lists for this title come first; hovering a poster prefetches that list.
    private var orderedServices: [StreamingService] {
        let listed = catalog.cachedAvailability(for: title, country: country)?.value?.sources(among: store.services).map(\.service) ?? []
        return listed + store.services.filter { !listed.contains($0) }
    }

    var body: some View {
        if saved.isEmpty {
            Button("Add to Watchlist", systemImage: "bookmark") { Task { await saveToBestSource() } }
            Menu("Add to Watchlist From") {
                ForEach(orderedServices) { service in Button(service.displayName) { save(in: service) } }
            }
        } else {
            Button("Remove from Watchlist", systemImage: "bookmark.slash") {
                withAnimation(.snappy) { saved.forEach { favorites.remove(id: $0.id) } }
                onNotice(CatalogNotice(text: "Removed from Watchlist"))
            }
        }
        Divider()
        Button("Show Details", systemImage: "info.circle", action: onOpen)
    }

    private func saveToBestSource() async {
        let availability = try? await catalog.availability(for: title, country: country)
        guard let service = availability?.sources(among: store.services).first?.service else {
            onNotice(CatalogNotice(text: "No enabled source lists this title. Choose one from Add to Watchlist From.", isConfirmation: false))
            return
        }
        save(in: service)
    }

    /// Saves an exact provider link when one is already cached; never spends a paid link lookup.
    private func save(in service: StreamingService) {
        let url = catalog.destinations.cachedResult(title, country: country)?.options
            .first { store.source(for: $0) == service && $0.url != nil }?.url ?? service.searchURL(for: title.displayTitle)
        let added = withAnimation(.snappy) { favorites.add(title: title.displayTitle, service: service, url: url, artwork: title.artwork) }
        onNotice(CatalogNotice(text: added ? "Saved to Watchlist · \(service.displayName)" : "Already in your Watchlist"))
    }
}

extension View {
    /// Adds the catalog poster context menu, plus any extra items after it.
    func catalogTitleMenu<Extra: View>(_ title: CatalogTitle, catalog: CatalogStore, store: WebViewStore, favorites: FavoritesStore, country: String,
                                       notice: Binding<CatalogNotice?>, onOpen: @escaping () -> Void,
                                       @ViewBuilder extra: () -> Extra = { EmptyView() }) -> some View {
        let extra = extra()
        return contextMenu {
            CatalogTitleMenu(title: title, catalog: catalog, store: store, favorites: favorites, country: country,
                             onOpen: onOpen, onNotice: { notice.wrappedValue = $0 })
            extra
        }
    }

    /// Shows a catalog notice as a capsule along the bottom edge, cleared after a moment.
    func catalogNotice(_ notice: Binding<CatalogNotice?>) -> some View {
        overlay(alignment: .bottom) {
            if let current = notice.wrappedValue {
                Label(current.text, systemImage: current.isConfirmation ? "checkmark.circle.fill" : "info.circle")
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .task(id: current) {
                        AccessibilityNotification.Announcement(current.text).post()
                        try? await Task.sleep(for: .seconds(current.isConfirmation ? 2.5 : 6))
                        withAnimation { if notice.wrappedValue == current { notice.wrappedValue = nil } }
                    }
            }
        }
        .animation(.snappy, value: notice.wrappedValue)
    }
}
