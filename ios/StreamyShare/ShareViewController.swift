import CloudKit
import CryptoKit
import UIKit
import UniformTypeIdentifiers

/// Share → Streamy from YouTube (or Safari on a YouTube page) saves the video to the iCloud watchlist directly, so it
/// appears in Streamy on every device without opening the app. Records match CloudSync's WatchlistItem format.
final class ShareViewController: UIViewController {
    private let label = UILabel()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        label.text = "Saving to Streamy…"
        label.font = .preferredFont(forTextStyle: .headline)
        label.textAlignment = .center
        label.numberOfLines = 0
        label.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
        ])
        Task { await save() }
    }

    private func save() async {
        let message: String
        do {
            guard let shared = await sharedURL(), let video = SharedVideo(shared) else {
                throw ShareError("Share a YouTube video to save it to Streamy.")
            }
            let details = await video.details()
            try await video.saveToWatchlist(title: details.title, artwork: details.artwork)
            message = "Saved to your Streamy watchlist\n\(details.title)"
        } catch {
            message = (error as? ShareError)?.message ?? "Couldn't save: \(error.localizedDescription)"
        }
        label.text = message
        try? await Task.sleep(for: .seconds(1.2))
        extensionContext?.completeRequest(returningItems: nil)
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

/// A YouTube video link in the canonical form Streamy stores (https://www.youtube.com/watch?v=ID).
private struct SharedVideo {
    let url: URL

    init?(_ shared: URL) {
        guard let components = URLComponents(url: shared, resolvingAgainstBaseURL: false) else { return nil }
        let host = components.host?.lowercased() ?? ""
        let parts = components.path.split(separator: "/").map(String.init)
        let id: String?
        if host == "youtu.be" { id = parts.first }
        else if host == "youtube.com" || host.hasSuffix(".youtube.com") {
            if parts.count == 2, ["shorts", "live", "embed"].contains(parts[0]) { id = parts[1] }
            else { id = components.queryItems?.first { $0.name == "v" }?.value }
        } else { id = nil }
        guard let id, !id.isEmpty, let url = URL(string: "https://www.youtube.com/watch?v=\(id)") else { return nil }
        self.url = url
    }

    /// Title and thumbnail from YouTube's public oEmbed endpoint; the link itself if that fails.
    func details() async -> (title: String, artwork: URL?) {
        struct OEmbed: Decodable { let title: String; let thumbnail_url: String? }
        var components = URLComponents(string: "https://www.youtube.com/oembed")!
        components.queryItems = [URLQueryItem(name: "url", value: url.absoluteString), URLQueryItem(name: "format", value: "json")]
        guard let request = components.url, let (data, _) = try? await URLSession.shared.data(from: request),
              let embed = try? JSONDecoder().decode(OEmbed.self, from: data) else { return ("YouTube video", nil) }
        return (embed.title, embed.thumbnail_url.flatMap(URL.init(string:)))
    }

    func saveToWatchlist(title: String, artwork: URL?) async throws {
        let id = UUID()
        let now = Date()
        // Same fields and date format as FavoriteItem in the app, so the synced item decodes there unchanged.
        let formatter = ISO8601DateFormatter()
        var item: [String: Any] = ["id": id.uuidString, "title": title, "service": "youtube", "url": url.absoluteString,
                                   "dateAdded": formatter.string(from: now), "modifiedAt": formatter.string(from: now)]
        if let artwork { item["artwork"] = artwork.absoluteString }
        let payload = try JSONSerialization.data(withJSONObject: item, options: [.sortedKeys])

        let zone = CKRecordZone.ID(zoneName: "Streamy", ownerName: CKCurrentUserDefaultName)
        let digest = SHA256.hash(data: Data("WatchlistItem|\(id.uuidString)".utf8)).map { String(format: "%02x", $0) }.joined()
        let record = CKRecord(recordType: "WatchlistItem", recordID: CKRecord.ID(recordName: "WatchlistItem-\(digest.prefix(40))", zoneID: zone))
        record["id"] = id.uuidString
        record["payload"] = payload
        record["modified"] = now
        _ = try await CKContainer(identifier: "iCloud.com.aditya.streamy").privateCloudDatabase.save(record)
    }
}
