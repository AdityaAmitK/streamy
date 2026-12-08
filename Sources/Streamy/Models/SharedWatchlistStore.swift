import Combine
import Foundation
import Observation

// MARK: - Shared Watchlist Models (matches backend watchlist:* RPCs)

struct SharedWatchlistSummary: Decodable, Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let code: String
    let name: String
    let role: String
    let isOwner: Bool
    let toWatchCount: Int
    let watchedCount: Int
    let memberCount: Int
    let liveMemberCount: Int
    let activePartyCode: String?
    let activePartyTitle: String?
    let isPlaying: Bool
    let seq: Int64
    let lastVisitedAt: Double
    let updatedAt: Double

    var isLive: Bool { liveMemberCount > 0 && activePartyCode != nil }
}

struct SharedWatchlistMember: Decodable, Identifiable, Equatable, Sendable {
    let subject: String
    let role: String
    let displayName: String
    let joinedAt: Double
    let lastVisitedAt: Double

    var id: String { subject }
    var isOwner: Bool { role == "owner" }
    var initials: String {
        let parts = displayName.split(separator: " ")
        if parts.count >= 2, let a = parts.first?.first, let b = parts.last?.first {
            return String([a, b]).uppercased()
        }
        return String(displayName.prefix(2)).uppercased()
    }
}

struct SharedWatchlistItem: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let watchlistId: String
    let position: Double
    let status: String
    let title: String
    let mediaUrl: String
    let canonicalUrl: String?
    let service: String?
    let posterUrl: String?
    let tmdbId: Int64?
    let mediaType: String?
    let addedBySubject: String
    let addedByName: String
    let note: String?
    let addedAt: Double
    let watchedAt: Double?
    let updatedAt: Double
    let seq: Int64
    let deleted: Bool

    var isWatched: Bool { status == "watched" }
    var url: URL? { URL(string: mediaUrl) }
    var artworkURL: URL? {
        if let posterUrl, let parsed = URL(string: posterUrl), parsed.scheme == "http" || parsed.scheme == "https" {
            return parsed
        }
        return url.flatMap(SharedWatchlistStore.youTubeThumbnailURL(for:))
    }
    var addedDate: Date { Date(timeIntervalSince1970: addedAt / 1000) }
    var watchedDate: Date? { watchedAt.map { Date(timeIntervalSince1970: $0 / 1000) } }

    var resolvedService: StreamingService {
        if let service, let matched = StreamingService(rawValue: service) { return matched }
        if let url = URL(string: mediaUrl), let host = url.host,
           let matched = StreamingService.allCases.first(where: { $0.owns(host: host) }) {
            return matched
        }
        return .youtube
    }
}

struct SharedWatchlistPreview: Decodable, Equatable, Sendable {
    let id: String
    let code: String
    let name: String
    let ownerName: String
    let memberCount: Int
    let toWatchCount: Int
    let alreadyMember: Bool
}

struct SharedWatchlistAddResult: Decodable, Sendable {
    let duplicate: Bool
    let item: SharedWatchlistItem?
    let existingItem: SharedWatchlistItem?
}

private struct SharedWatchlistDetailReply: Decodable, Sendable {
    let watchlist: SharedWatchlistSummary
    let members: [SharedWatchlistMember]
}

private struct SharedWatchlistChangesReply: Decodable, Sendable {
    let items: [SharedWatchlistItem]
    let seq: Int64
    let hasMore: Bool
    let delta: Bool
}

private struct SharedWatchlistCreateReply: Decodable, Sendable {
    let id: String
    let code: String
    let name: String
}

private struct SharedWatchlistJoinReply: Decodable, Sendable {
    let id: String
    let code: String
    let name: String
    let joined: Bool
}

private struct SharedWatchlistRotateReply: Decodable, Sendable {
    let code: String
}

// MARK: - Store

@Observable
@MainActor
final class SharedWatchlistStore {
    static let shared = SharedWatchlistStore()

    var watchlists: [SharedWatchlistSummary] = []
    var selectedWatchlistID: String?
    var itemsByList: [String: [SharedWatchlistItem]] = [:]
    var membersByList: [String: [SharedWatchlistMember]] = [:]
    var isLoading = false
    var lastError: String?
    var bannerMessage: String?

    @ObservationIgnored private var listSub: AnyCancellable?
    @ObservationIgnored private var detailSub: AnyCancellable?
    @ObservationIgnored private var changesSub: AnyCancellable?
    @ObservationIgnored private var subscribedWatchlistID: String?
    @ObservationIgnored private var seqByList: [String: Int64] = [:]
    @ObservationIgnored private var bannerTask: Task<Void, Never>?

    private init() {}

    var selectedWatchlist: SharedWatchlistSummary? {
        guard let id = selectedWatchlistID else { return nil }
        return watchlists.first { $0.id == id }
    }

    func items(for watchlistID: String) -> [SharedWatchlistItem] {
        itemsByList[watchlistID] ?? []
    }

    func toWatchItems(for watchlistID: String) -> [SharedWatchlistItem] {
        (itemsByList[watchlistID] ?? [])
            .filter { !$0.deleted && !$0.isWatched }
            .sorted { $0.position < $1.position }
    }

    func watchedItems(for watchlistID: String) -> [SharedWatchlistItem] {
        (itemsByList[watchlistID] ?? [])
            .filter { !$0.deleted && $0.isWatched }
            .sorted { ($0.watchedAt ?? $0.updatedAt) > ($1.watchedAt ?? $1.updatedAt) }
    }

    func members(for watchlistID: String) -> [SharedWatchlistMember] {
        membersByList[watchlistID] ?? []
    }

    func inviteURL(for code: String) -> URL {
        URL(string: "https://streamy.adityakinjawadekar.com/list/\(code.uppercased())")!
    }

    // MARK: - Subscriptions

    func start() {
        guard listSub == nil, let client = AccountSync.shared.client, StreamyAccount.shared.user != nil else { return }
        listSub = client.subscribe(to: "watchlist:list", args: [:], onUpdate: { [weak self] (lists: [SharedWatchlistSummary]) in
            guard let self else { return }
            self.watchlists = lists
            if let selected = self.selectedWatchlistID, !lists.contains(where: { $0.id == selected }) {
                self.selectWatchlist(nil)
            }
        }, onError: { [weak self] _ in
            self?.listSub = nil
        })
    }

    func stop() {
        listSub?.cancel()
        listSub = nil
        unsubscribeDetail()
        watchlists = []
        selectedWatchlistID = nil
        itemsByList = [:]
        membersByList = [:]
        seqByList = [:]
    }

    func refresh() async {
        guard let client = AccountSync.shared.client, StreamyAccount.shared.user != nil else {
            stop()
            return
        }
        start()
        if let lists: [SharedWatchlistSummary] = try? await client.call("watchlist:list", args: [:]) {
            watchlists = lists
        }
        if let id = selectedWatchlistID {
            await fetchLatestChanges(for: id)
        }
    }

    func selectWatchlist(_ id: String?) {
        selectedWatchlistID = id
        guard let id else {
            unsubscribeDetail()
            return
        }
        if subscribedWatchlistID == id && changesSub != nil { return }
        subscribeToWatchlist(id)
    }

    private func unsubscribeDetail() {
        detailSub?.cancel()
        detailSub = nil
        changesSub?.cancel()
        changesSub = nil
        subscribedWatchlistID = nil
    }

    private func subscribeToWatchlist(_ watchlistID: String) {
        unsubscribeDetail()
        guard let client = AccountSync.shared.client, StreamyAccount.shared.user != nil else { return }
        subscribedWatchlistID = watchlistID

        detailSub = client.subscribe(
            to: "watchlist:detail",
            args: ["watchlistId": watchlistID],
            onUpdate: { [weak self] (reply: SharedWatchlistDetailReply?) in
                guard let self, let reply else { return }
                self.membersByList[watchlistID] = reply.members
                if let idx = self.watchlists.firstIndex(where: { $0.id == watchlistID }) {
                    self.watchlists[idx] = reply.watchlist
                }
            },
            onError: { [weak self] _ in
                self?.detailSub = nil
            }
        )

        // Initial snapshot subscription; backend publishes watchlist:changes on every item mutation.
        changesSub = client.subscribe(
            to: "watchlist:changes",
            args: ["watchlistId": watchlistID, "limit": 200],
            onUpdate: { [weak self] (reply: SharedWatchlistChangesReply?) in
                guard let self, let reply else { return }
                self.applyChanges(reply, for: watchlistID)
            },
            onError: { [weak self] _ in
                self?.changesSub = nil
            }
        )
    }

    private func fetchLatestChanges(for watchlistID: String) async {
        guard let client = AccountSync.shared.client, StreamyAccount.shared.user != nil else { return }
        let since = seqByList[watchlistID] ?? 0
        var args: [String: Any] = ["watchlistId": watchlistID, "limit": 200]
        if since > 0 { args["sinceSeq"] = since }
        if let reply: SharedWatchlistChangesReply = try? await client.call("watchlist:changes", args: args) {
            applyChanges(reply, for: watchlistID)
        }
    }

    private func applyChanges(_ reply: SharedWatchlistChangesReply, for watchlistID: String) {
        if !reply.delta {
            itemsByList[watchlistID] = reply.items.filter { !$0.deleted }
        } else {
            var map = Dictionary(uniqueKeysWithValues: (itemsByList[watchlistID] ?? []).map { ($0.id, $0) })
            for item in reply.items {
                if item.deleted {
                    map.removeValue(forKey: item.id)
                } else {
                    map[item.id] = item
                }
            }
            itemsByList[watchlistID] = Array(map.values)
        }
        seqByList[watchlistID] = max(seqByList[watchlistID] ?? 0, reply.seq)
    }

    // MARK: - Mutations

    @discardableResult
    func create(name: String) async -> String? {
        guard let client = AccountSync.shared.client, StreamyAccount.shared.user != nil else {
            lastError = "Sign in to create a shared watchlist."
            return nil
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        isLoading = true
        lastError = nil
        defer { isLoading = false }
        do {
            let reply: SharedWatchlistCreateReply = try await client.call("watchlist:create", args: ["name": trimmed])
            await refresh()
            selectWatchlist(reply.id)
            showBanner("Created \(reply.name)")
            return reply.id
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func preview(code: String) async -> SharedWatchlistPreview? {
        guard let client = AccountSync.shared.client, StreamyAccount.shared.user != nil else { return nil }
        let normalized = code.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard normalized.count == 6 else { return nil }
        return try? await client.call("watchlist:preview", args: ["code": normalized])
    }

    @discardableResult
    func joinByCode(_ code: String) async -> String? {
        guard let client = AccountSync.shared.client, StreamyAccount.shared.user != nil else {
            lastError = "Sign in to join a shared watchlist."
            return nil
        }
        let normalized = Self.extractCode(from: code)
        guard normalized.count == 6 else {
            lastError = "Enter a valid 6-character invite code or link."
            return nil
        }
        isLoading = true
        lastError = nil
        defer { isLoading = false }
        do {
            let reply: SharedWatchlistJoinReply = try await client.call("watchlist:joinByCode", args: ["code": normalized])
            await refresh()
            selectWatchlist(reply.id)
            showBanner(reply.joined ? "Joined \(reply.name)" : "Opened \(reply.name)")
            return reply.id
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    func rename(watchlistID: String, name: String) async -> Bool {
        guard let client = AccountSync.shared.client else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        do {
            try await client.callVoid("watchlist:rename", args: ["watchlistId": watchlistID, "name": trimmed])
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func addItem(
        watchlistID: String,
        title: String,
        url: URL,
        service: StreamingService? = nil,
        posterURL: URL? = nil,
        tmdbID: Int64? = nil,
        mediaType: String? = nil,
        note: String? = nil,
        allowDuplicate: Bool = false,
        toTop: Bool = false
    ) async -> SharedWatchlistAddResult? {
        guard let client = AccountSync.shared.client, StreamyAccount.shared.user != nil else {
            lastError = "Sign in to add to a shared watchlist."
            return nil
        }
        var resolvedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        var resolvedPoster = posterURL.flatMap { ($0.scheme == "http" || $0.scheme == "https") ? $0 : nil }
        let detectedService = service ?? StreamingService.allCases.first { $0.owns(host: url.host ?? "") }
        let suspiciousTitle = resolvedTitle.isEmpty
            || resolvedTitle == detectedService?.displayName
            || resolvedTitle == url.host
            || resolvedTitle.contains("\n")
            || resolvedTitle.localizedCaseInsensitiveContains("[music]")
            || resolvedTitle.range(of: #"^\d{1,2}:\d{2}(:\d{2})?$"#, options: .regularExpression) != nil
        if suspiciousTitle || resolvedPoster == nil {
            if let meta = await Self.fetchOEmbedMetadata(for: url) {
                if suspiciousTitle {
                    resolvedTitle = meta.title
                }
                if resolvedPoster == nil {
                    resolvedPoster = meta.artwork
                }
            }
        }
        if resolvedPoster == nil {
            resolvedPoster = Self.youTubeThumbnailURL(for: url)
        }
        if resolvedTitle.isEmpty {
            resolvedTitle = detectedService?.displayName ?? url.host ?? "Video"
        }
        var args: [String: Any] = [
            "watchlistId": watchlistID,
            "title": resolvedTitle,
            "mediaUrl": url.absoluteString,
            "allowDuplicate": allowDuplicate,
            "toTop": toTop,
        ]
        if let detectedService { args["service"] = detectedService.rawValue }
        if let resolvedPoster { args["posterUrl"] = resolvedPoster.absoluteString }
        if let tmdbID { args["tmdbId"] = tmdbID }
        if let mediaType { args["mediaType"] = mediaType }
        if let note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { args["note"] = note }

        do {
            let reply: SharedWatchlistAddResult = try await client.call("watchlist:addItem", args: args)
            if let added = reply.item {
                var list = itemsByList[watchlistID] ?? []
                list.removeAll { $0.id == added.id }
                list.append(added)
                itemsByList[watchlistID] = list
                let listName = watchlists.first(where: { $0.id == watchlistID })?.name ?? "Shared Watchlist"
                showBanner("Added to \(listName)")
            } else if reply.duplicate {
                showBanner("Already in To Watch")
            }
            return reply
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func setWatched(_ watched: Bool, watchlistID: String, itemID: String) async {
        guard let client = AccountSync.shared.client else { return }
        do {
            let updated: SharedWatchlistItem = try await client.call("watchlist:updateItem", args: [
                "watchlistId": watchlistID,
                "itemId": itemID,
                "status": watched ? "watched" : "to_watch",
            ])
            var list = itemsByList[watchlistID] ?? []
            if let idx = list.firstIndex(where: { $0.id == itemID }) {
                list[idx] = updated
                itemsByList[watchlistID] = list
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func moveItem(watchlistID: String, itemID: String, beforeItemID: String? = nil, afterItemID: String? = nil) async {
        guard let client = AccountSync.shared.client else { return }
        var args: [String: Any] = ["watchlistId": watchlistID, "itemId": itemID]
        if let beforeItemID { args["beforeItemId"] = beforeItemID }
        if let afterItemID { args["afterItemId"] = afterItemID }
        do {
            try await client.callVoid("watchlist:moveItem", args: args)
        } catch {
            lastError = error.localizedDescription
        }
    }

    func removeItem(watchlistID: String, itemID: String) async {
        guard let client = AccountSync.shared.client else { return }
        // Optimistic local removal.
        itemsByList[watchlistID]?.removeAll { $0.id == itemID }
        do {
            try await client.callVoid("watchlist:removeItem", args: ["watchlistId": watchlistID, "itemId": itemID])
        } catch {
            lastError = error.localizedDescription
            await fetchLatestChanges(for: watchlistID)
        }
    }

    func rotateInvite(watchlistID: String) async -> String? {
        guard let client = AccountSync.shared.client else { return nil }
        do {
            let reply: SharedWatchlistRotateReply = try await client.call("watchlist:rotateInvite", args: ["watchlistId": watchlistID])
            showBanner("Invite link updated")
            return reply.code
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func leave(watchlistID: String) async -> Bool {
        guard let client = AccountSync.shared.client else { return false }
        do {
            try await client.callVoid("watchlist:leave", args: ["watchlistId": watchlistID])
            if selectedWatchlistID == watchlistID { selectWatchlist(nil) }
            watchlists.removeAll { $0.id == watchlistID }
            itemsByList.removeValue(forKey: watchlistID)
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    func delete(watchlistID: String) async -> Bool {
        guard let client = AccountSync.shared.client else { return false }
        do {
            try await client.callVoid("watchlist:delete", args: ["watchlistId": watchlistID])
            if selectedWatchlistID == watchlistID { selectWatchlist(nil) }
            watchlists.removeAll { $0.id == watchlistID }
            itemsByList.removeValue(forKey: watchlistID)
            return true
        } catch {
            lastError = error.localizedDescription
            return false
        }
    }

    // MARK: - Helpers

    nonisolated static func youTubeVideoID(for url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased() else { return nil }
        let parts = components.path.split(separator: "/").map(String.init)
        if host == "youtu.be" {
            return parts.first
        }
        if host == "youtube.com" || host.hasSuffix(".youtube.com") {
            if parts.count >= 2, ["shorts", "live", "embed"].contains(parts[0]) {
                return parts[1]
            }
            return components.queryItems?.first { $0.name == "v" }?.value
        }
        return nil
    }

    nonisolated static func youTubeThumbnailURL(for url: URL) -> URL? {
        guard let id = youTubeVideoID(for: url), !id.isEmpty else { return nil }
        return URL(string: "https://i.ytimg.com/vi/\(id)/mqdefault.jpg")
    }

    private static func fetchOEmbedMetadata(for url: URL) async -> (title: String, artwork: URL?)? {
        guard let host = url.host?.lowercased(),
              host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com") else {
            return nil
        }
        struct OEmbed: Decodable {
            let title: String
            let thumbnail_url: String?
        }
        var comps = URLComponents(string: "https://www.youtube.com/oembed")
        comps?.queryItems = [
            URLQueryItem(name: "url", value: url.absoluteString),
            URLQueryItem(name: "format", value: "json"),
        ]
        guard let reqURL = comps?.url else { return nil }
        do {
            let (data, response) = try await URLSession.shared.data(from: reqURL)
            guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else { return nil }
            let decoded = try JSONDecoder().decode(OEmbed.self, from: data)
            return (decoded.title, decoded.thumbnail_url.flatMap(URL.init(string:)))
        } catch {
            return nil
        }
    }

    static func extractCode(from input: String) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), url.host != nil || url.scheme == "streamy" {
            let parts = url.pathComponents.filter { $0 != "/" }
            if let last = parts.last, last.count == 6 {
                return last.uppercased()
            }
        }
        return trimmed.uppercased()
    }

    private func showBanner(_ text: String) {
        bannerMessage = text
        bannerTask?.cancel()
        bannerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.bannerMessage = nil
        }
    }
}
