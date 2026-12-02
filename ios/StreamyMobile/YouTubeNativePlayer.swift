import AVFoundation
import AVKit
import SwiftUI
import UIKit

/// Enables default subtitles on any `AVPlayerItem` once its legible tracks load (preferring English / device language).
@MainActor
enum DefaultSubtitles {
    static func enable(on item: AVPlayerItem) {
        Task { @MainActor in
            guard let group = try? await item.asset.loadMediaSelectionGroup(for: .legible),
                  !group.options.isEmpty else { return }
            let preferredLangs = Locale.preferredLanguages.compactMap { Locale(identifier: $0).language.languageCode?.identifier.lowercased() } + ["en"]
            let candidates = group.options.filter { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) }
            let pool = candidates.isEmpty ? group.options : candidates
            let chosen = preferredLangs.lazy.compactMap { code in
                pool.first { $0.locale?.language.languageCode?.identifier.lowercased() == code }
            }.first ?? pool.first
            if let chosen {
                item.select(chosen, in: group)
            }
        }
    }
}

/// Resolves a YouTube watch/shorts/live/`youtu.be` URL into a natively playable `AVPlayerItem` using YouTube's
/// iOS InnerTube player endpoint (no WebView required).
///
/// - When YouTube returns `hlsManifestUrl` (live streams and some VODs), `AVPlayer` plays it directly.
/// - Otherwise, YouTube's iOS client returns separate fMP4 `adaptiveFormats` (`video/mp4` + `audio/mp4`), each with
///   `initRange` and an ISO-BMFF `sidx` segment index (`indexRange`). We fetch each tiny `sidx` box (~1.5 KB),
///   synthesize standard HLS v7 fMP4 playlists (including WebVTT subtitle tracks when present), and serve them via
///   `AVAssetResourceLoaderDelegate` while `AVPlayer` streams all media bytes directly from `googlevideo.com`.
enum YouTubeStreamResolver {
    struct ByteRange: Sendable {
        let start: Int64
        let end: Int64
        var length: Int64 { end - start + 1 }
    }

    struct AdaptiveTrack: Sendable {
        let url: URL
        let mimeType: String
        let codecs: String
        let width: Int?
        let height: Int?
        let bitrate: Int
        let initRange: ByteRange
        let indexRange: ByteRange
    }

    struct CaptionTrack: Sendable {
        let name: String
        let languageCode: String
        let vttURL: URL
    }

    struct ResolvedStream: Sendable {
        let title: String
        let author: String?
        let isLive: Bool
        let captions: [CaptionTrack]
        let kind: Kind

        enum Kind: Sendable {
            case hls(URL)
            case muxed(URL)
            case adaptiveFMP4(video: AdaptiveTrack, audio: AdaptiveTrack)
        }
    }

    enum ResolveError: LocalizedError {
        case invalidVideoID
        case unplayable(String)
        case noCompatibleStream
        case invalidSegmentIndex

        var errorDescription: String? {
            switch self {
            case .invalidVideoID: "Not a YouTube video link."
            case .unplayable(let reason): reason
            case .noCompatibleStream: "No natively playable stream was returned."
            case .invalidSegmentIndex: "Couldn't read stream segment index."
            }
        }
    }

    static let clientVersion = "20.10.4"
    static let userAgent = "com.google.ios.youtube/\(clientVersion) (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)"

    static func videoID(from url: URL) -> String? {
        let host = (url.host ?? "").lowercased()
        let parts = url.pathComponents.filter { $0 != "/" }
        if host == "youtu.be" || host.hasSuffix(".youtu.be") {
            return parts.first.flatMap(validID)
        }
        guard host == "youtube.com" || host.hasSuffix(".youtube.com") else { return nil }
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let v = components.queryItems?.first(where: { $0.name == "v" })?.value {
            return validID(v)
        }
        if parts.count >= 2, ["shorts", "live", "embed", "v"].contains(parts[0]) {
            return validID(parts[1])
        }
        return nil
    }

    private static func validID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count == 11,
              trimmed.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) else { return nil }
        return trimmed
    }

    static func resolve(url: URL) async throws -> ResolvedStream {
        guard let id = videoID(from: url) else { throw ResolveError.invalidVideoID }
        return try await resolve(videoID: id)
    }

    static func resolve(videoID: String) async throws -> ResolvedStream {
        var request = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false")!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let payload: [String: Any] = [
            "videoId": videoID,
            "contentCheckOk": true,
            "racyCheckOk": true,
            "context": [
                "client": [
                    "clientName": "IOS",
                    "clientVersion": clientVersion,
                    "deviceMake": "Apple",
                    "deviceModel": "iPhone16,2",
                    "osName": "iOS",
                    "osVersion": "18.3.2.22D82",
                    "hl": Locale.current.language.languageCode?.identifier ?? "en",
                    "gl": Locale.current.region?.identifier ?? "IN",
                ]
            ],
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ResolveError.unplayable("YouTube returned HTTP \(http.statusCode).")
        }

        let decoded = try JSONDecoder().decode(PlayerResponse.self, from: data)
        if let status = decoded.playabilityStatus, status.status != "OK" {
            throw ResolveError.unplayable(status.reason ?? "YouTube marked this video as \(status.status ?? "unplayable").")
        }

        let title = decoded.videoDetails?.title ?? "YouTube"
        let author = decoded.videoDetails?.author
        let isLive = decoded.videoDetails?.isLiveContent ?? false
        let captions = (decoded.captions?.playerCaptionsTracklistRenderer?.captionTracks ?? []).compactMap { $0.asCaptionTrack() }
        guard let streaming = decoded.streamingData else { throw ResolveError.noCompatibleStream }

        if let hlsString = streaming.hlsManifestUrl, let hlsURL = URL(string: hlsString) {
            return ResolvedStream(title: title, author: author, isLive: isLive, captions: captions, kind: .hls(hlsURL))
        }

        let adaptive = streaming.adaptiveFormats ?? []
        let mp4Videos = adaptive.compactMap { format -> AdaptiveTrack? in
            guard let track = format.asAdaptiveTrack(),
                  track.mimeType.hasPrefix("video/mp4"),
                  track.codecs.contains("avc1") else { return nil }
            return track
        }.sorted { lhs, rhs in
            if (lhs.height ?? 0) != (rhs.height ?? 0) { return (lhs.height ?? 0) > (rhs.height ?? 0) }
            return lhs.bitrate > rhs.bitrate
        }

        let mp4Audios = adaptive.compactMap { format -> AdaptiveTrack? in
            guard let track = format.asAdaptiveTrack(),
                  track.mimeType.hasPrefix("audio/mp4"),
                  track.codecs.contains("mp4a") else { return nil }
            return track
        }.sorted { $0.bitrate > $1.bitrate }

        if let video = mp4Videos.first, let audio = mp4Audios.first {
            return ResolvedStream(title: title, author: author, isLive: isLive, captions: captions, kind: .adaptiveFMP4(video: video, audio: audio))
        }

        let muxed = (streaming.formats ?? []).filter {
            guard $0.url != nil, let mime = $0.mimeType?.lowercased() else { return false }
            return mime.hasPrefix("video/mp4")
        }.sorted { ($0.height ?? 0) > ($1.height ?? 0) }
        if let muxedString = muxed.first?.url, let muxedURL = URL(string: muxedString) {
            return ResolvedStream(title: title, author: author, isLive: isLive, captions: captions, kind: .muxed(muxedURL))
        }

        throw ResolveError.noCompatibleStream
    }

    struct PreparedPlayback {
        let item: AVPlayerItem
        /// Retained for the lifetime of `AVPlayer` when serving synthesized HLS playlists.
        let resourceLoader: YouTubeHLSResourceLoader?
    }

    @MainActor static func preparePlayback(for stream: ResolvedStream) async throws -> PreparedPlayback {
        let headers = ["User-Agent": userAgent]
        switch stream.kind {
        case .hls(let url), .muxed(let url):
            let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
            return PreparedPlayback(item: AVPlayerItem(asset: asset), resourceLoader: nil)

        case .adaptiveFMP4(let video, let audio):
            async let videoSegmentsTask = fetchSidxSegments(for: video)
            async let audioSegmentsTask = fetchSidxSegments(for: audio)
            let (videoSegments, audioSegments) = try await (videoSegmentsTask, audioSegmentsTask)

            let loader = YouTubeHLSResourceLoader(
                video: video,
                videoSegments: videoSegments,
                audio: audio,
                audioSegments: audioSegments,
                captions: stream.captions
            )
            let masterURL = URL(string: "\(YouTubeHLSResourceLoader.scheme)://youtube/master.m3u8")!
            let asset = AVURLAsset(url: masterURL, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
            asset.resourceLoader.setDelegate(loader, queue: loader.queue)
            return PreparedPlayback(item: AVPlayerItem(asset: asset), resourceLoader: loader)
        }
    }

    // MARK: - ISO-BMFF `sidx` Parser

    struct MediaSegment: Sendable {
        let offset: Int64
        let length: Int64
        let duration: Double
    }

    private static func fetchSidxSegments(for track: AdaptiveTrack) async throws -> [MediaSegment] {
        var req = URLRequest(url: track.url, timeoutInterval: 15)
        req.setValue("bytes=\(track.indexRange.start)-\(track.indexRange.end)", forHTTPHeaderField: "Range")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ResolveError.unplayable("Stream index returned HTTP \(http.statusCode).")
        }
        return try parseSidx(data: data, indexEnd: track.indexRange.end)
    }

    private static func parseSidx(data: Data, indexEnd: Int64) throws -> [MediaSegment] {
        guard data.count >= 32 else { throw ResolveError.invalidSegmentIndex }
        let bytes = [UInt8](data)

        func u16(_ i: Int) -> UInt16 {
            (UInt16(bytes[i]) << 8) | UInt16(bytes[i + 1])
        }
        func u32(_ i: Int) -> UInt32 {
            (UInt32(bytes[i]) << 24) | (UInt32(bytes[i + 1]) << 16) | (UInt32(bytes[i + 2]) << 8) | UInt32(bytes[i + 3])
        }
        func u64(_ i: Int) -> UInt64 {
            (UInt64(u32(i)) << 32) | UInt64(u32(i + 4))
        }

        // Verify 'sidx' box header
        guard bytes[4] == 0x73, bytes[5] == 0x69, bytes[6] == 0x64, bytes[7] == 0x78 else {
            throw ResolveError.invalidSegmentIndex
        }
        let version = bytes[8]
        let timescale = Double(u32(16))
        guard timescale > 0 else { throw ResolveError.invalidSegmentIndex }

        let firstOffset: Int64
        var cursor: Int
        if version == 0 {
            firstOffset = Int64(u32(24))
            cursor = 28
        } else {
            guard data.count >= 40 else { throw ResolveError.invalidSegmentIndex }
            firstOffset = Int64(u64(28))
            cursor = 36
        }

        guard cursor + 4 <= bytes.count else { throw ResolveError.invalidSegmentIndex }
        let referenceCount = Int(u16(cursor + 2))
        cursor += 4

        var currentOffset = indexEnd + 1 + firstOffset
        var segments: [MediaSegment] = []
        segments.reserveCapacity(referenceCount)

        for _ in 0..<referenceCount {
            guard cursor + 12 <= bytes.count else { break }
            let word0 = u32(cursor)
            let subsegmentDuration = u32(cursor + 4)
            cursor += 12

            let referencedSize = Int64(word0 & 0x7FFF_FFFF)
            let duration = Double(subsegmentDuration) / timescale
            if referencedSize > 0 && duration > 0 {
                segments.append(MediaSegment(offset: currentOffset, length: referencedSize, duration: duration))
            }
            currentOffset += referencedSize
        }

        guard !segments.isEmpty else { throw ResolveError.invalidSegmentIndex }
        return segments
    }

    // MARK: - InnerTube JSON

    private struct PlayerResponse: Decodable {
        let playabilityStatus: PlayabilityStatus?
        let streamingData: StreamingData?
        let videoDetails: VideoDetails?
        let captions: CaptionsContainer?
    }

    private struct CaptionsContainer: Decodable {
        let playerCaptionsTracklistRenderer: CaptionTracklist?
    }

    private struct CaptionTracklist: Decodable {
        let captionTracks: [CaptionTrackJSON]?
    }

    private struct CaptionTrackJSON: Decodable {
        let baseUrl: String?
        let languageCode: String?
        let name: CaptionName?

        struct CaptionName: Decodable {
            let simpleText: String?
            let runs: [Run]?
            struct Run: Decodable { let text: String? }
            var display: String? { simpleText ?? runs?.compactMap(\.text).joined() }
        }

        func asCaptionTrack() -> CaptionTrack? {
            guard let baseUrl, var components = URLComponents(string: baseUrl) else { return nil }
            var items = components.queryItems ?? []
            items.removeAll { $0.name == "fmt" }
            items.append(URLQueryItem(name: "fmt", value: "vtt"))
            components.queryItems = items
            guard let vttURL = components.url else { return nil }
            let lang = languageCode ?? "en"
            let label = (name?.display ?? lang).replacingOccurrences(of: "\"", with: "")
            return CaptionTrack(name: label, languageCode: lang, vttURL: vttURL)
        }
    }

    private struct PlayabilityStatus: Decodable {
        let status: String?
        let reason: String?
    }

    private struct VideoDetails: Decodable {
        let title: String?
        let author: String?
        let isLiveContent: Bool?
    }

    private struct StreamingData: Decodable {
        let hlsManifestUrl: String?
        let formats: [Format]?
        let adaptiveFormats: [Format]?
    }

    private struct RangeJSON: Decodable {
        let start: String?
        let end: String?

        var byteRange: ByteRange? {
            guard let start, let end, let s = Int64(start), let e = Int64(end), e >= s else { return nil }
            return ByteRange(start: s, end: e)
        }
    }

    private struct Format: Decodable {
        let url: String?
        let mimeType: String?
        let width: Int?
        let height: Int?
        let bitrate: Int?
        let initRange: RangeJSON?
        let indexRange: RangeJSON?

        func asAdaptiveTrack() -> AdaptiveTrack? {
            guard let urlString = url, let parsedURL = URL(string: urlString),
                  let rawMime = mimeType,
                  let initR = initRange?.byteRange,
                  let indexR = indexRange?.byteRange else { return nil }
            let lower = rawMime.lowercased()
            let codecs: String
            if let range = rawMime.range(of: "codecs=\"") {
                let tail = rawMime[range.upperBound...]
                codecs = String(tail.prefix { $0 != "\"" })
            } else {
                codecs = ""
            }
            return AdaptiveTrack(
                url: parsedURL,
                mimeType: lower,
                codecs: codecs,
                width: width,
                height: height,
                bitrate: bitrate ?? 0,
                initRange: initR,
                indexRange: indexR
            )
        }
    }
}

/// Serves in-memory HLS v7 fMP4 master, video, audio, and WebVTT subtitle playlists to `AVPlayer`.
/// All actual video/audio/caption bytes load directly from `googlevideo.com` / `youtube.com`.
final class YouTubeHLSResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let scheme = "streamy-yt"
    let queue = DispatchQueue(label: "com.aditya.streamy.youtube.hls")

    private let playlists: [String: Data]

    init(
        video: YouTubeStreamResolver.AdaptiveTrack,
        videoSegments: [YouTubeStreamResolver.MediaSegment],
        audio: YouTubeStreamResolver.AdaptiveTrack,
        audioSegments: [YouTubeStreamResolver.MediaSegment],
        captions: [YouTubeStreamResolver.CaptionTrack]
    ) {
        let totalDuration = max(1, videoSegments.reduce(0) { $0 + $1.duration })
        let bandwidth = max(video.bitrate + audio.bitrate, 500_000)
        let resolution: String = {
            if let w = video.width, let h = video.height { return ",RESOLUTION=\(w)x\(h)" }
            return ""
        }()
        let codecs: String = {
            let parts = [video.codecs, audio.codecs].filter { !$0.isEmpty }
            return parts.isEmpty ? "" : ",CODECS=\"\(parts.joined(separator: ","))\""
        }()

        var map: [String: Data] = [
            "video.m3u8": Data(Self.buildMediaPlaylist(track: video, segments: videoSegments).utf8),
            "audio.m3u8": Data(Self.buildMediaPlaylist(track: audio, segments: audioSegments).utf8),
        ]

        var masterLines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-INDEPENDENT-SEGMENTS",
            "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"audio\",NAME=\"Audio\",DEFAULT=YES,AUTOSELECT=YES,URI=\"\(Self.scheme)://youtube/audio.m3u8\"",
        ]

        let defaultCaptionIndex = captions.firstIndex { $0.languageCode.lowercased().hasPrefix("en") } ?? (captions.isEmpty ? nil : 0)
        for (idx, cap) in captions.enumerated() {
            let name = "sub-\(idx).m3u8"
            let isDefault = idx == defaultCaptionIndex ? "YES" : "NO"
            masterLines.append(
                "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"\(cap.name)\",LANGUAGE=\"\(cap.languageCode)\",DEFAULT=\(isDefault),AUTOSELECT=YES,URI=\"\(Self.scheme)://youtube/\(name)\""
            )
            let subPlaylist = """
            #EXTM3U
            #EXT-X-VERSION:7
            #EXT-X-PLAYLIST-TYPE:VOD
            #EXT-X-TARGETDURATION:\(Int(ceil(totalDuration)))
            #EXT-X-MEDIA-SEQUENCE:0
            #EXTINF:\(String(format: "%.3f", totalDuration)),
            \(cap.vttURL.absoluteString)
            #EXT-X-ENDLIST
            """
            map[name] = Data(subPlaylist.utf8)
        }

        let subsAttr = captions.isEmpty ? "" : ",SUBTITLES=\"subs\""
        masterLines.append("#EXT-X-STREAM-INF:BANDWIDTH=\(bandwidth)\(resolution)\(codecs),AUDIO=\"audio\"\(subsAttr)")
        masterLines.append("\(Self.scheme)://youtube/video.m3u8")

        map["master.m3u8"] = Data(masterLines.joined(separator: "\n").utf8)
        self.playlists = map
    }

    private static func buildMediaPlaylist(
        track: YouTubeStreamResolver.AdaptiveTrack,
        segments: [YouTubeStreamResolver.MediaSegment]
    ) -> String {
        let targetDuration = max(1, Int(ceil(segments.map(\.duration).max() ?? 6.0)))
        let urlString = track.url.absoluteString
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            "#EXT-X-TARGETDURATION:\(targetDuration)",
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXT-X-MAP:URI=\"\(urlString)\",BYTERANGE=\"\(track.initRange.length)@\(track.initRange.start)\"",
        ]
        lines.reserveCapacity(lines.count + segments.count * 3 + 1)
        for seg in segments {
            lines.append(String(format: "#EXTINF:%.6f,", seg.duration))
            lines.append("#EXT-X-BYTERANGE:\(seg.length)@\(seg.offset)")
            lines.append(urlString)
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n")
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard let url = loadingRequest.request.url, url.scheme == Self.scheme else { return false }
        guard let payload = playlists[url.lastPathComponent] else {
            loadingRequest.finishLoading(with: URLError(.fileDoesNotExist))
            return true
        }

        if let info = loadingRequest.contentInformationRequest {
            info.contentType = "application/vnd.apple.mpegurl"
            info.contentLength = Int64(payload.count)
            info.isByteRangeAccessSupported = false
        }
        loadingRequest.dataRequest?.respond(with: payload)
        loadingRequest.finishLoading()
        return true
    }
}

/// `AVPlayerViewController` that fills edge-to-edge across the notch in landscape and fits cleanly in portrait.
final class EdgeToEdgePlayerViewController: AVPlayerViewController {
    var onDismiss: (() -> Void)?
    private var lastIsLandscape: Bool?
    private var readyObservation: NSKeyValueObservation?

    override func viewDidLoad() {
        super.viewDidLoad()
        readyObservation = player?.currentItem?.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .readyToPlay else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastIsLandscape = nil
                self.applyGravity(for: self.view.bounds.size)
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        applyGravity(for: view.bounds.size)
    }

    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate { _ in
            self.applyGravity(for: size)
        }
    }

    private func applyGravity(for size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        let isLandscape = size.width > size.height
        if lastIsLandscape != isLandscape {
            lastIsLandscape = isLandscape
            videoGravity = isLandscape ? .resizeAspectFill : .resizeAspect
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed {
            readyObservation?.invalidate()
            readyObservation = nil
            player?.pause()
            onDismiss?()
        }
    }
}

/// Presents `EdgeToEdgePlayerViewController` modally so iOS provides its native auto-hiding close (`×`) button
/// and swipe-down dismissal with zero custom overlay bars.
struct NativeAVPlayerView: UIViewControllerRepresentable {
    let player: AVPlayer
    let onDismiss: () -> Void

    func makeUIViewController(context: Context) -> HostViewController {
        HostViewController(player: player, onDismiss: onDismiss)
    }

    func updateUIViewController(_ host: HostViewController, context: Context) {
        host.update(player: player, onDismiss: onDismiss)
    }

    final class HostViewController: UIViewController {
        private var player: AVPlayer
        private var onDismiss: () -> Void
        private var didPresent = false
        private weak var playerController: EdgeToEdgePlayerViewController?

        init(player: AVPlayer, onDismiss: @escaping () -> Void) {
            self.player = player
            self.onDismiss = onDismiss
            super.init(nibName: nil, bundle: nil)
            view.backgroundColor = .black
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func update(player: AVPlayer, onDismiss: @escaping () -> Void) {
            self.player = player
            self.onDismiss = onDismiss
            if let playerController {
                if playerController.player !== player { playerController.player = player }
                playerController.onDismiss = onDismiss
            }
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard !didPresent else { return }
            didPresent = true
            let controller = EdgeToEdgePlayerViewController()
            controller.player = player
            controller.allowsPictureInPicturePlayback = true
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            controller.updatesNowPlayingInfoCenter = true
            controller.showsPlaybackControls = true
            controller.modalPresentationStyle = .fullScreen
            controller.onDismiss = onDismiss
            playerController = controller
            present(controller, animated: false)
        }
    }
}

/// Full-screen native YouTube player powered by `AVPlayer`:
/// - Pure native `AVPlayerViewController` (no custom top bar)
/// - Fills edge-to-edge across the notch in landscape, fits cleanly in portrait
/// - Subtitles enabled by default
struct YouTubeNativePlayerScreen: View {
    let url: URL
    let onFallbackToWeb: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    @State private var partyTimeObserver: Any?
    @State private var partyHandlerID = "ios-youtube-\(UUID().uuidString)"
    @State private var resourceLoader: YouTubeHLSResourceLoader?
    @State private var statusObservation: NSKeyValueObservation?
    @State private var title = "YouTube"
    @State private var statusMessage: String?
    @State private var isLoading = true

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let player {
                NativeAVPlayerView(player: player) {
                    stopPlayback()
                    dismiss()
                }
                .ignoresSafeArea()
            } else if isLoading {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.large).tint(.white)
                    Text("Loading native stream…").font(.subheadline).foregroundStyle(.white.opacity(0.8))
                }
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle).foregroundStyle(.yellow)
                    Text(statusMessage ?? "Couldn't start native playback.")
                        .font(.subheadline)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    HStack(spacing: 12) {
                        Button("Use Web Player") { onFallbackToWeb() }
                            .buttonStyle(.borderedProminent)
                        Button("Open in YouTube") { InAppPlayer.shared.openInServiceApp(url) }
                            .buttonStyle(.bordered)
                    }
                    Button("Close") { dismiss() }
                        .foregroundStyle(.white.opacity(0.75))
                        .padding(.top, 4)
                }
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(player != nil)
        .persistentSystemOverlays(player != nil ? .hidden : .automatic)
        .task(id: url) { await loadStream() }
        .onDisappear { stopPlayback() }
    }

    private func loadStream() async {
        stopPlayback()
        isLoading = true
        statusMessage = nil
        do {
            let resolved = try await YouTubeStreamResolver.resolve(url: url)
            title = resolved.title
            let prepared = try await YouTubeStreamResolver.preparePlayback(for: resolved)
            let avPlayer = AVPlayer(playerItem: prepared.item)
            avPlayer.allowsExternalPlayback = true
            resourceLoader = prepared.resourceLoader
            statusObservation = prepared.item.observe(\.status, options: [.new]) { item, _ in
                if item.status == .readyToPlay {
                    Task { @MainActor in DefaultSubtitles.enable(on: item) }
                } else if item.status == .failed {
                    let message = item.error?.localizedDescription ?? "AVPlayer couldn't play this stream."
                    Task { @MainActor in
                        stopPlayback()
                        statusMessage = message
                    }
                }
            }
            self.player = avPlayer
            isLoading = false
            // Wire bidirectional Watch Party sync to native AVPlayer.
            let streamURL = url
            WatchPartyStore.shared.registerPlaybackHandler(id: partyHandlerID) { [weak avPlayer] playing, position, rate in
                guard let avPlayer, WatchPartyStore.shared.matchesPartyMedia(streamURL) else { return false }
                let currentSec = avPlayer.currentTime().seconds
                if !currentSec.isFinite || abs(currentSec - position) > 1.5 {
                    let cm = CMTime(seconds: max(0, position), preferredTimescale: 600)
                    avPlayer.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
                }
                let targetRate = Float(min(4.0, max(0.25, rate > 0 ? rate : 1.0)))
                if playing {
                    avPlayer.playImmediately(atRate: targetRate)
                } else {
                    avPlayer.pause()
                }
                return true
            }
            partyTimeObserver = avPlayer.addPeriodicTimeObserver(forInterval: CMTime(seconds: 1, preferredTimescale: 600), queue: .main) { [weak avPlayer] time in
                MainActor.assumeIsolated {
                    guard let avPlayer else { return }
                    let pos = time.seconds.isFinite ? max(0, time.seconds) : 0
                    let dur = avPlayer.currentItem?.duration.seconds ?? 0
                    let safeDur = dur.isFinite ? max(0, dur) : 0
                    // Treat buffering (.waitingToPlayAtSpecifiedRate) as playing so transient stalls never broadcast a pause.
                    let playing = avPlayer.timeControlStatus != .paused
                    WatchPartyStore.shared.reportLocalPlayback(url: streamURL, playing: playing, position: pos, duration: safeDur)
                }
            }
            avPlayer.play()
        } catch {
            isLoading = false
            statusMessage = error.localizedDescription
        }
    }

    private func stopPlayback() {
        if let obs = partyTimeObserver, let player {
            player.removeTimeObserver(obs)
        }
        partyTimeObserver = nil
        WatchPartyStore.shared.unregisterPlaybackHandler(id: partyHandlerID)
        statusObservation?.invalidate()
        statusObservation = nil
        player?.pause()
        player = nil
        resourceLoader = nil
    }
}
