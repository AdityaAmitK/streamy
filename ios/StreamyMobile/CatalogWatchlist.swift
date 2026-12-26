import SwiftUI

/// A short confirmation shown after saving or removing a title.
struct CatalogNotice: Equatable {
    let text: String
    var isConfirmation = true
}

/// Matches catalog and Movie of the Night providers to Streamy sources. Same rules as the Mac's
/// `WebViewStore.source(for:)`, over every source rather than the Mac's enabled list.
@MainActor enum SourceMatch {
    static var services: [StreamingService] { StreamingService.allCases }

    static func source(for destination: StreamingDestination) -> StreamingService? {
        if let host = destination.url?.host, let source = services.first(where: { $0.owns(host: host) }) { return source }
        return services.first { $0.matchesCatalogProvider(destination.service.name) }
    }
}

/// Saves catalog titles with the provider's own title page rather than a search. A port of the Mac's
/// `CatalogWatchlist.save`, so both apps store the same exact links.
@MainActor
enum CatalogWatchlist {
    /// Gets the exact link from Movie of the Night (cached for a week, otherwise one counted request) and saves it.
    /// With no `preferred` source, the best listed source is used. Falls back to the source's search page only when
    /// no exact link is available, and says why.
    static func save(_ title: CatalogTitle, in preferred: StreamingService?, catalog: CatalogStore, favorites: FavoritesStore,
                     country: String, onProgress: (CatalogNotice) -> Void) async -> CatalogNotice {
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
            guard let url = option.url, let service = SourceMatch.source(for: option), preferred == nil || service == preferred else { return nil }
            return (service, url, accessRank(option.type))
        }
        .enumerated().min { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }?.element
        if let exact {
            let added = withAnimation(.snappy) { favorites.add(title: title.displayTitle, service: exact.service, url: exact.url, artwork: title.artwork) }
            return CatalogNotice(text: added ? "Saved to Watchlist · \(exact.service.displayName)" : (favorites.lastError ?? "Already in your Watchlist"),
                                 isConfirmation: added || favorites.lastError == nil)
        }

        var fallback = preferred
        if fallback == nil { fallback = (try? await catalog.availability(for: title, country: country))?.sources(among: SourceMatch.services).first?.service }
        guard let service = fallback else {
            return CatalogNotice(text: lookupError ?? "No source lists this title. Choose one from Save To.", isConfirmation: false)
        }
        let added = withAnimation(.snappy) {
            favorites.add(title: title.displayTitle, service: service, url: service.searchURL(for: title.displayTitle), artwork: title.artwork)
        }
        guard added else { return CatalogNotice(text: favorites.lastError ?? "Already in your Watchlist", isConfirmation: favorites.lastError == nil) }
        let reason = lookupError ?? (links.available ? "No direct \(service.displayName) link is listed for this title."
                                                      : "Direct links aren’t available right now.")
        return CatalogNotice(text: "Saved with a \(service.displayName) search link. \(reason)", isConfirmation: false)
    }

    /// Resolves the best direct provider link via Movie of the Night (or falls back to the service's search page)
    /// and sends it to `device` via Play On.
    static func playOn(_ title: CatalogTitle, to device: StreamyDevice, in preferred: StreamingService? = nil,
                       catalog: CatalogStore, country: String, onProgress: (CatalogNotice) -> Void) async -> CatalogNotice {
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
            guard let url = option.url, let service = SourceMatch.source(for: option), preferred == nil || service == preferred else { return nil }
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
                service = (try? await catalog.availability(for: title, country: country))?.sources(among: SourceMatch.services).first?.service
                    ?? SourceMatch.services.first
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

/// Long-press actions for a catalog poster, so a title can be saved without opening its details.
struct CatalogTitleMenu: View {
    let title: CatalogTitle
    let catalog: CatalogStore
    let favorites: FavoritesStore
    let country: String
    let services: [StreamingService]
    let onNotice: (CatalogNotice) -> Void

    private var saved: [FavoriteItem] { favorites.items.filter { $0.title == title.displayTitle } }
    private var orderedServices: [StreamingService] {
        let listed = catalog.cachedAvailability(for: title, country: country)?.value?.sources(among: services).map(\.service) ?? []
        return listed + services.filter { !listed.contains($0) }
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
            Button("Save to Watchlist", systemImage: "bookmark") { save(in: nil) }
            Menu("Save From…", systemImage: "bookmark.circle") {
                ForEach(orderedServices) { service in Button(service.displayName) { save(in: service) } }
            }
        } else {
            Button("Remove from Watchlist", systemImage: "bookmark.slash", role: .destructive) {
                withAnimation(.snappy) { saved.forEach { favorites.remove(id: $0.id) } }
                onNotice(CatalogNotice(text: "Removed from Watchlist"))
            }
        }
        if title.kind == "tv" {
            let following = catalog.followed.contains { $0.key == title.key }
            Button(following ? "Unfollow" : "Follow Series", systemImage: following ? "minus.circle" : "plus.circle") { catalog.toggleFollow(title) }
        }
    }

    private func save(in service: StreamingService?) {
        Task {
            let notice = await CatalogWatchlist.save(title, in: service, catalog: catalog, favorites: favorites, country: country, onProgress: onNotice)
            onNotice(notice)
        }
    }

    private func playOn(_ device: StreamyDevice) {
        Task {
            let notice = await CatalogWatchlist.playOn(title, to: device, catalog: catalog, country: country, onProgress: onNotice)
            onNotice(notice)
        }
    }
}

extension View {
    /// Shows a notice as a capsule above the bottom edge, cleared after a moment and announced to VoiceOver.
    func catalogNotice(_ notice: Binding<CatalogNotice?>) -> some View {
        overlay(alignment: .bottom) {
            if let current = notice.wrappedValue {
                Label(current.text, systemImage: current.isConfirmation ? "checkmark.circle.fill" : "info.circle")
                    .font(.subheadline.weight(.medium))
                    .multilineTextAlignment(.leading)
                    .padding(.horizontal, 16).padding(.vertical, 11)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(color: .black.opacity(0.2), radius: 10, y: 4)
                    .padding(.horizontal, 24).padding(.bottom, 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .onTapGesture { notice.wrappedValue = nil }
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
