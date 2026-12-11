import UIKit
import UniformTypeIdentifiers

/// Share → Streamy from YouTube, Safari, or any streaming app saves directly to your Personal Watchlist
/// or any Shared Watchlist in 1 tap — without opening the main app.
final class ShareViewController: UIViewController {
    private let stack = UIStackView()
    private let titleLabel = UILabel()
    private let statusLabel = UILabel()
    private let buttonsStack = UIStackView()

    private var pendingVideo: SharedLink?
    private var pendingDetails: (title: String, artwork: URL?)?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        stack.axis = .vertical
        stack.spacing = 14
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.text = "Save to Streamy"
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 2

        statusLabel.text = "Loading…"
        statusLabel.font = .preferredFont(forTextStyle: .subheadline)
        statusLabel.textColor = .secondaryLabel
        statusLabel.textAlignment = .center
        statusLabel.numberOfLines = 0

        buttonsStack.axis = .vertical
        buttonsStack.spacing = 10

        stack.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(statusLabel)
        stack.addArrangedSubview(buttonsStack)
        view.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
        ])

        Task { await prepare() }
    }

    private func prepare() async {
        do {
            guard let shared = await sharedURL(), let link = SharedLink(shared) else {
                throw ShareError("Share a video link to save it to Streamy.")
            }
            pendingVideo = link
            async let detailsTask = link.details()
            async let listsTask = fetchSharedWatchlists()
            async let roomsTask = fetchPartyRooms()
            let (details, lists, rooms) = await (detailsTask, listsTask, roomsTask)
            pendingDetails = details
            titleLabel.text = details.title

            if lists.isEmpty && rooms.isEmpty {
                statusLabel.text = "Saving to Personal Watchlist…"
                try await link.saveToPersonalWatchlist(title: details.title, artwork: details.artwork)
                finish(message: "Saved to Personal Watchlist")
            } else {
                statusLabel.text = "Choose a destination"
                addDestinationButton(title: "Personal Watchlist", subtitle: "Private", isPrimary: true) { [weak self] in
                    await self?.savePersonal()
                }
                for room in rooms.prefix(3) {
                    let roomTitle = room.name.isEmpty ? (room.title.isEmpty ? "Watch Party (\(room.code))" : room.title) : room.name
                    addDestinationButton(title: "Party: \(roomTitle)", subtitle: "Queue · \(room.code)", isPrimary: false) { [weak self] in
                        await self?.saveToParty(room, displayName: roomTitle)
                    }
                }
                for list in lists.prefix(5) {
                    addDestinationButton(title: list.name, subtitle: "Shared · \(list.toWatchCount) to watch", isPrimary: false) { [weak self] in
                        await self?.saveShared(list)
                    }
                }
            }
        } catch {
            finish(message: (error as? ShareError)?.message ?? "Couldn't save: \(error.localizedDescription)")
        }
    }

    private func addDestinationButton(title: String, subtitle: String, isPrimary: Bool, action: @escaping @MainActor () async -> Void) {
        var config = isPrimary ? UIButton.Configuration.filled() : UIButton.Configuration.tinted()
        config.title = title
        config.subtitle = subtitle
        config.cornerStyle = .medium
        config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16)
        let btn = UIButton(configuration: config, primaryAction: UIAction { _ in
            Task { @MainActor in
                self.buttonsStack.isHidden = true
                self.statusLabel.text = "Saving to \(title)…"
                await action()
            }
        })
        buttonsStack.addArrangedSubview(btn)
    }

    private func savePersonal() async {
        guard let link = pendingVideo, let details = pendingDetails else { return }
        do {
            try await link.saveToPersonalWatchlist(title: details.title, artwork: details.artwork)
            finish(message: "Saved to Personal Watchlist")
        } catch {
            finish(message: (error as? ShareError)?.message ?? "Couldn't save: \(error.localizedDescription)")
        }
    }

    private func saveShared(_ list: ShareWatchlistInfo) async {
        guard let link = pendingVideo, let details = pendingDetails else { return }
        do {
            let duplicate = try await link.saveToSharedWatchlist(watchlistId: list.id, title: details.title, artwork: details.artwork)
            finish(message: duplicate ? "Already in \(list.name)" : "Added to \(list.name)")
        } catch {
            finish(message: (error as? ShareError)?.message ?? "Couldn't save: \(error.localizedDescription)")
        }
    }

    private func saveToParty(_ room: SharePartyRoomInfo, displayName: String) async {
        guard let link = pendingVideo, let details = pendingDetails else { return }
        do {
            try await link.addToPartyQueue(code: room.code, title: details.title, artwork: details.artwork)
            finish(message: "Queued in \(displayName)")
        } catch {
            finish(message: (error as? ShareError)?.message ?? "Couldn't queue: \(error.localizedDescription)")
        }
    }

    private func finish(message: String) {
        buttonsStack.isHidden = true
        statusLabel.text = message
        Task {
            try? await Task.sleep(for: .seconds(1.0))
            extensionContext?.completeRequest(returningItems: nil)
        }
    }

    private func fetchSharedWatchlists() async -> [ShareWatchlistInfo] {
        guard let api = StreamyRelay.apiURL, let token = await StreamyAccount.shared.validAccessToken() else { return [] }
        var request = URLRequest(url: api.appendingPathComponent("v1/rpc"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["fn": "watchlist:list", "args": [:]])
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else { return [] }
        struct Envelope: Decodable { let value: [ShareWatchlistInfo] }
        return (try? JSONDecoder().decode(Envelope.self, from: data).value) ?? []
    }

    private func fetchPartyRooms() async -> [SharePartyRoomInfo] {
        guard let api = StreamyRelay.apiURL, let token = await StreamyAccount.shared.validAccessToken() else { return [] }
        var request = URLRequest(url: api.appendingPathComponent("v1/rpc"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["fn": "watchParty:myRooms", "args": [:]])
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else { return [] }
        struct Envelope: Decodable { let value: [SharePartyRoomInfo] }
        return (try? JSONDecoder().decode(Envelope.self, from: data).value) ?? []
    }

    /// The first web link in the shared items, or one inside shared text (YouTube shares "title + link" as text).
    private func sharedURL() async -> URL? {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            if let url = try? await provider.loadItem(forTypeIdentifier: UTType.url.identifier) as? URL, url.scheme?.hasPrefix("http") == true { return url }
        }
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            guard let text = try? await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier) as? String else { continue }
            let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
            if let match = detector?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)), let url = match.url { return url }
        }
        return nil
    }
}

private struct ShareError: Error { let message: String; init(_ message: String) { self.message = message } }

private struct ShareWatchlistInfo: Decodable {
    let id: String
    let name: String
    let toWatchCount: Int
}

private struct SharePartyRoomInfo: Decodable {
    let code: String
    let name: String
    let title: String
}

private struct SharedLink {
    let url: URL
    let service: String

    init?(_ shared: URL) {
        guard let components = URLComponents(url: shared, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased(), !host.isEmpty else { return nil }
        let parts = components.path.split(separator: "/").map(String.init)
        if host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com") {
            let id: String?
            if host == "youtu.be" { id = parts.first }
            else if parts.count == 2, ["shorts", "live", "embed"].contains(parts[0]) { id = parts[1] }
            else { id = components.queryItems?.first { $0.name == "v" }?.value }
            guard let id, !id.isEmpty, let canonical = URL(string: "https://www.youtube.com/watch?v=\(id)") else { return nil }
            self.url = canonical
            self.service = "youtube"
            return
        }
        self.url = shared
        if host.contains("netflix.com") { self.service = "netflix" }
        else if host.contains("primevideo.com") || host.contains("amazon.") { self.service = "primevideo" }
        else if host.contains("hotstar.com") { self.service = "jiohotstar" }
        else if host.contains("sonyliv.com") { self.service = "sonyliv" }
        else if host.contains("zee5.com") { self.service = "zee5" }
        else if host.contains("fancode.com") { self.service = "fancode" }
        else { self.service = "youtube" }
    }

    func details() async -> (title: String, artwork: URL?) {
        if service == "youtube" {
            struct OEmbed: Decodable { let title: String; let thumbnail_url: String? }
            var components = URLComponents(string: "https://www.youtube.com/oembed")!
            components.queryItems = [URLQueryItem(name: "url", value: url.absoluteString), URLQueryItem(name: "format", value: "json")]
            if let request = components.url, let (data, _) = try? await URLSession.shared.data(from: request),
               let embed = try? JSONDecoder().decode(OEmbed.self, from: data) {
                return (embed.title, embed.thumbnail_url.flatMap(URL.init(string:)))
            }
            return ("YouTube video", nil)
        }
        return (url.host ?? "Shared video", nil)
    }

    func saveToPersonalWatchlist(title: String, artwork: URL?) async throws {
        let id = UUID()
        let now = Date()
        let formatter = ISO8601DateFormatter()
        var item: [String: Any] = ["id": id.uuidString, "title": title, "service": service, "url": url.absoluteString,
                                   "dateAdded": formatter.string(from: now), "modifiedAt": formatter.string(from: now)]
        if let artwork { item["artwork"] = artwork.absoluteString }
        let payload = try JSONSerialization.data(withJSONObject: item, options: [.sortedKeys])
        let edit: [String: Any] = ["type": "WatchlistItem", "itemId": id.uuidString, "data": String(decoding: payload, as: UTF8.self),
                                   "deleted": false, "modified": now.timeIntervalSince1970 * 1000]
        _ = try await postRPC(fn: "sync:push", args: ["items": [edit]])
    }

    func saveToSharedWatchlist(watchlistId: String, title: String, artwork: URL?) async throws -> Bool {
        var args: [String: Any] = [
            "watchlistId": watchlistId,
            "title": title,
            "mediaUrl": url.absoluteString,
            "service": service,
        ]
        if let artwork { args["posterUrl"] = artwork.absoluteString }
        let data = try await postRPC(fn: "watchlist:addItem", args: args)
        struct Reply: Decodable {
            struct Val: Decodable { let duplicate: Bool }
            let value: Val
        }
        return (try? JSONDecoder().decode(Reply.self, from: data).value.duplicate) ?? false
    }

    func addToPartyQueue(code: String, title: String, artwork: URL?) async throws {
        var args: [String: Any] = [
            "code": code,
            "title": title,
            "mediaUrl": url.absoluteString,
            "service": service,
        ]
        if let artwork { args["posterUrl"] = artwork.absoluteString }
        _ = try await postRPC(fn: "watchParty:addToQueue", args: args)
    }

    private func postRPC(fn: String, args: [String: Any]) async throws -> Data {
        guard let api = StreamyRelay.apiURL, let token = await StreamyAccount.shared.validAccessToken() else {
            throw ShareError("Open Streamy and sign in first.")
        }
        var request = URLRequest(url: api.appendingPathComponent("v1/rpc"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["fn": fn, "args": args])
        struct Failure: Decodable { let error: String }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw ShareError((try? JSONDecoder().decode(Failure.self, from: data))?.error ?? "Couldn't save to Streamy.")
        }
        return data
    }
}
