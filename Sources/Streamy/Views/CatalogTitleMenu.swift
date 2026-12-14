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
        if !DeviceDirectory.shared.others.isEmpty {
            Menu("Play On", systemImage: "arrow.up.forward.app") {
                ForEach(DeviceDirectory.shared.others) { device in
                    Button(device.name, systemImage: device.symbol) { playOn(device) }
                }
            }
        }
        if saved.isEmpty {
            Button("Add to Watchlist", systemImage: "bookmark") { save(in: nil) }
            Menu("Add to Watchlist From") {
                ForEach(orderedServices) { service in Button(service.displayName) { save(in: service) } }
            }
        } else {
            Button("Remove from Watchlist", systemImage: "bookmark.slash") {
                withAnimation(.snappy) { saved.forEach { favorites.remove(id: $0.id) } }
                onNotice(CatalogNotice(text: "Removed from Watchlist"))
            }
        }
        if !SharedWatchlistStore.shared.watchlists.isEmpty {
            Menu("Add to Shared Watchlist", systemImage: "person.2") {
                ForEach(SharedWatchlistStore.shared.watchlists.prefix(8)) { list in
                    Button(list.name) {
                        saveToShared(list)
                    }
                }
            }
        }
        Divider()
        Button("Show Details", systemImage: "info.circle", action: onOpen)
    }

    private func saveToShared(_ list: SharedWatchlistSummary) {
        Task {
            let service = orderedServices.first ?? .youtube
            let url = service.searchURL(for: title.displayTitle)
            if let res = await SharedWatchlistStore.shared.addItem(
                watchlistID: list.id,
                title: title.displayTitle,
                url: url,
                service: service,
                posterURL: title.artwork,
                tmdbID: Int64(title.id),
                mediaType: title.kind == "movie" ? "movie" : "tv"
            ) {
                onNotice(CatalogNotice(text: res.duplicate ? "Already in \(list.name)" : "Added to \(list.name)"))
            }
        }
    }

    private func save(in service: StreamingService?) {
        Task {
            let notice = await CatalogWatchlist.save(title, in: service, catalog: catalog, store: store, favorites: favorites,
                                                     country: country, onProgress: onNotice)
            onNotice(notice)
        }
    }

    private func playOn(_ device: StreamyDevice) {
        Task {
            let notice = await CatalogWatchlist.playOn(title, to: device, catalog: catalog, store: store, country: country, onProgress: onNotice)
            onNotice(notice)
        }
    }
}

/// Saves catalog titles with the provider's own title page rather than a search.
@MainActor
enum CatalogWatchlist {
    /// Gets the exact link from Movie of the Night (cached for a week, otherwise one counted request) and saves it.
    /// With no `preferred` source, the best listed enabled source is used. Falls back to the source's search page
    /// only when no exact link is available, and says why.
    static func save(_ title: CatalogTitle, in preferred: StreamingService?, catalog: CatalogStore, store: WebViewStore,
                     favorites: FavoritesStore, country: String, onProgress: (CatalogNotice) -> Void) async -> CatalogNotice {
        let links = catalog.destinations
        var options: [StreamingDestination] = []
        var lookupError: String?
        if links.available {
            if links.cachedResult(title, country: country)?.stale != false {
                onProgress(CatalogNotice(text: "Finding the provider link…", isConfirmation: false))
            }
            do { options = try await links.lookup(title, country: country).options }
            catch { lookupError = error.localizedDescription }
        }
        let exact = options.compactMap { option -> (service: StreamingService, url: URL, rank: Int)? in
            guard let url = option.url, let service = store.source(for: option), preferred == nil || service == preferred else { return nil }
            return (service, url, accessRank(option.type))
        }
        .enumerated().min { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }?.element
        if let exact {
            let added = withAnimation(.snappy) { favorites.add(title: title.displayTitle, service: exact.service, url: exact.url, artwork: title.artwork) }
            return CatalogNotice(text: added ? "Saved to Watchlist · \(exact.service.displayName)" : (favorites.lastError ?? "Already in your Watchlist"),
                                 isConfirmation: added || favorites.lastError == nil)
        }

        var fallback = preferred
        if fallback == nil { fallback = (try? await catalog.availability(for: title, country: country))?.sources(among: store.services).first?.service }
        guard let service = fallback else {
            return CatalogNotice(text: lookupError ?? "No enabled source lists this title. Choose one from Add to Watchlist From.", isConfirmation: false)
        }
        let added = withAnimation(.snappy) {
            favorites.add(title: title.displayTitle, service: service, url: service.searchURL(for: title.displayTitle), artwork: title.artwork)
        }
        guard added else { return CatalogNotice(text: favorites.lastError ?? "Already in your Watchlist", isConfirmation: favorites.lastError == nil) }
        let reason = lookupError ?? (links.available ? "No direct \(service.displayName) link is listed for this title."
                                                      : "Add a Movie of the Night key in Settings for direct links.")
        return CatalogNotice(text: "Saved with a \(service.displayName) search link. \(reason)", isConfirmation: false)
    }

    /// Resolves the best direct provider link via Movie of the Night (or falls back to the service's search page)
    /// and sends it to `device` via Play On.
    static func playOn(_ title: CatalogTitle, to device: StreamyDevice, in preferred: StreamingService? = nil,
                       catalog: CatalogStore, store: WebViewStore, country: String,
                       onProgress: (CatalogNotice) -> Void) async -> CatalogNotice {
        let links = catalog.destinations
        var options: [StreamingDestination] = []
        var lookupError: String?
        if links.available {
            if links.cachedResult(title, country: country)?.stale != false {
                onProgress(CatalogNotice(text: "Finding link for \(device.name)…", isConfirmation: false))
            }
            do { options = try await links.lookup(title, country: country).options }
            catch { lookupError = error.localizedDescription }
        }
        let exact = options.compactMap { option -> (service: StreamingService, url: URL, rank: Int)? in
            guard let url = option.url, let service = store.source(for: option), preferred == nil || service == preferred else { return nil }
            return (service, url, accessRank(option.type))
        }
        .enumerated().min { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }?.element
        let fallbackOption = exact == nil && preferred == nil
            ? options.compactMap { option -> (name: String, url: URL, rank: Int)? in
                guard let url = option.url else { return nil }
                return (option.service.name, url, accessRank(option.type))
            }
            .enumerated().min { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }?.element
            : nil

        let targetURL: URL
        let label: String
        if let exact {
            targetURL = exact.url
            label = exact.service.displayName
        } else if let fallbackOption {
            targetURL = fallbackOption.url
            label = fallbackOption.name
        } else {
            var service = preferred
            if service == nil {
                service = (try? await catalog.availability(for: title, country: country))?.sources(among: store.services).first?.service
                    ?? store.services.first
            }
            guard let service else {
                return CatalogNotice(text: lookupError ?? "No playable link found for this title.", isConfirmation: false)
            }
            targetURL = service.searchURL(for: title.displayTitle)
            label = service.displayName
        }

        do {
            try await PlayRequests.send(title: title.displayTitle, url: targetURL, to: device)
            return CatalogNotice(text: "Sent to \(device.name) · \(label)")
        } catch {
            return CatalogNotice(text: "Couldn’t send to \(device.name): \(error.localizedDescription)", isConfirmation: false)
        }
    }

    /// Included-with-membership links first, then free, add-on, rent, and buy.
    private static func accessRank(_ type: String) -> Int {
        ["subscription", "free", "addon", "rent", "buy"].firstIndex(of: type) ?? 5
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
