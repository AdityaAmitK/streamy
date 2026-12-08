import AppKit
import SwiftUI

/// New uploads from the user's YouTube subscriptions, newest first, at the top of Home.
struct SubscriptionsShelf: View {
    let store: WebViewStore
    let favorites: FavoritesStore
    private var feed: YouTubeSubscriptions { store.subscriptions }
    private static let feedURL = URL(string: "https://www.youtube.com/feed/subscriptions")!

    /// What the user has already played from YouTube, by watch address, so cards can show progress.
    private var played: [URL: PlaybackItem] {
        Dictionary(store.history.items.filter { $0.service == .youtube }.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(title: "New from Your Subscriptions") {
                if feed.isRefreshing {
                    ProgressView().controlSize(.small).accessibilityLabel("Updating")
                }
                if feed.status != .signedOut {
                    HeaderAction(title: "Open in YouTube") { store.open(Self.feedURL, in: .youtube) }
                }
            }
            content
        }
    }

    @ViewBuilder private var content: some View {
        if !feed.videos.isEmpty {
            let played = played
            Shelf {
                ForEach(feed.videos) { video in
                    let entry = played[video.url]
                    CardButton { store.open(video.url, in: .youtube) } label: {
                        WideCard(title: video.title, subtitle: [video.channel, video.age].filter { !$0.isEmpty }.joined(separator: " · "),
                                 artwork: video.artwork, service: .youtube,
                                 progress: entry.flatMap { $0.isInProgress ? $0.progress : nil },
                                 watched: entry.map { !$0.isInProgress && $0.position > 5 } ?? false,
                                 badge: video.isLive ? "LIVE" : video.duration, badgeIsLive: video.isLive)
                    }
                    .help(video.channel.isEmpty ? video.title : "\(video.title)\n\(video.channel)")
                    .contextMenu { menu(video) }
                }
            }
        } else {
            switch feed.status {
            case .signedOut:
                notice("Sign in to YouTube to see new videos from the channels you follow.", action: "Sign In to YouTube") { store.select(.youtube) }
            case .failed(let message):
                notice(message, action: "Try Again") { Task { await feed.refresh(force: true) } }
            default:
                placeholders
            }
        }
    }

    @ViewBuilder private func menu(_ video: YouTubeFeedVideo) -> some View {
        Button("Play", systemImage: "play.fill") { store.open(video.url, in: .youtube) }
        Button("Add to Watchlist", systemImage: "bookmark") {
            _ = favorites.add(title: video.title, service: .youtube, url: video.url, artwork: video.artwork)
        }
        .disabled(favorites.contains(url: video.url))
        if !SharedWatchlistStore.shared.watchlists.isEmpty {
            Menu("Add to Shared Watchlist", systemImage: "person.2") {
                ForEach(SharedWatchlistStore.shared.watchlists.prefix(8)) { list in
                    Button(list.name) {
                        Task {
                            _ = await SharedWatchlistStore.shared.addItem(
                                watchlistID: list.id,
                                title: video.title,
                                url: video.url,
                                service: .youtube,
                                posterURL: video.artwork
                            )
                        }
                    }
                }
            }
        }
        PlayOnDeviceMenu(title: video.title, url: video.url)
        Button("Copy Link", systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(video.url.absoluteString, forType: .string)
        }
        Divider()
        Button("Refresh Subscriptions", systemImage: "arrow.clockwise") { Task { await feed.refresh(force: true) } }
    }

    private func notice(_ text: String, action: String, perform: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            ServiceBadge(service: .youtube, size: 28)
            Text(text).font(.callout).foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Button(action, action: perform)
        }
        .padding(14)
        .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var placeholders: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 16) {
                ForEach(0..<6, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 7) {
                        RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.quaternary.opacity(0.5))
                            .frame(width: Layout.wideCard.width, height: Layout.wideCard.width * 9 / 16)
                        RoundedRectangle(cornerRadius: 3).fill(.quaternary.opacity(0.5)).frame(width: 180, height: 10)
                        RoundedRectangle(cornerRadius: 3).fill(.quaternary.opacity(0.4)).frame(width: 110, height: 9)
                    }
                }
            }
        }
        .scrollDisabled(true)
        .scrollIndicators(.never)
        .accessibilityElement()
        .accessibilityLabel("Loading subscriptions")
    }
}
