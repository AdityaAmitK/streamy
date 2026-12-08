import Combine
import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Platform-agnostic Watch Party models (matches the backend's watchParty functions)

struct WatchPartyRoom: Decodable, Equatable, Sendable {
    let id: String
    let code: String
    let name: String?
    let watchlistId: String?
    let creatorSubject: String?
    let hostSubject: String
    let hostPeerId: String
    let hostName: String
    let title: String
    let mediaUrl: String
    let service: String?
    let posterUrl: String?
    let currentQueueItemId: String?
    let isPlaying: Bool
    let positionSec: Double
    let playbackRate: Double
    let stateVersion: Double
    let updatedAt: Double
    let updatedBy: String
    let updatedByPeerId: String
    let allowParticipantControl: Bool
    let status: String
    let createdAt: Double

    var isActive: Bool { status == "active" }
    var hasMedia: Bool { !mediaUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var displayName: String {
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return title.isEmpty ? "Watch Party" : title
    }
    var resolvedService: StreamingService? {
        guard let url = URL(string: mediaUrl), url.scheme?.lowercased() == "https", let host = url.host else { return nil }
        if let service, let matched = StreamingService(rawValue: service), matched.owns(host: host) { return matched }
        return StreamingService.allCases.first { $0.owns(host: host) }
    }
}

struct WatchPartyQueueItem: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let mediaUrl: String
    let service: String?
    let posterUrl: String?
    let addedBySubject: String
    let addedByName: String
    let addedAt: Double

    var resolvedService: StreamingService? {
        guard let url = URL(string: mediaUrl), url.scheme?.lowercased() == "https", let host = url.host else { return nil }
        if let service, let matched = StreamingService(rawValue: service), matched.owns(host: host) { return matched }
        return StreamingService.allCases.first { $0.owns(host: host) }
    }
}

struct WatchPartySavedRoom: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let code: String
    let name: String
    let title: String
    let mediaUrl: String
    let service: String?
    let posterUrl: String?
    let hostName: String
    let memberCount: Int
    let queueCount: Int
    let isPlaying: Bool
    let status: String
    let isCreator: Bool
    let lastVisitedAt: Double
    let updatedAt: Double

    var resolvedService: StreamingService? {
        guard let url = URL(string: mediaUrl), url.scheme?.lowercased() == "https", let host = url.host else { return nil }
        if let service, let matched = StreamingService(rawValue: service), matched.owns(host: host) { return matched }
        return StreamingService.allCases.first { $0.owns(host: host) }
    }
}

struct WatchPartyMember: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let peerId: String
    let subject: String
    let displayName: String
    let platform: String
    let role: String
    let voiceJoined: Bool
    let voiceMuted: Bool
    let reportedPositionSec: Double?
    let reportedPlaying: Bool?
    let lastSeenAt: Double

    var isHost: Bool { role == "host" }
    var platformSymbol: String {
        switch platform {
        case "macos": "laptopcomputer"
        case "ipados": "ipad"
        case "ios": "iphone"
        case "web": "globe"
        case "android": "smartphone"
        default: "display"
        }
    }
}

struct WatchPartyStateReply: Decodable, Sendable {
    let party: WatchPartyRoom
    let members: [WatchPartyMember]
    let queue: [WatchPartyQueueItem]?
    let serverNow: Double
}

struct WatchPartyMessage: Decodable, Identifiable, Equatable, Sendable {
    let id: String
    let subject: String
    let displayName: String
    let platform: String
    let kind: String
    let body: String
    let createdAt: Double

    var isSystem: Bool { kind == "system" }
    var isReaction: Bool { kind == "reaction" }
}

struct WatchPartySignal: Decodable, Identifiable, Sendable {
    let id: String
    let fromPeerId: String
    let toPeerId: String
    let kind: String
    let payload: String
    let createdAt: Double
}

private struct WatchPartyJoinReply: Decodable, Sendable {
    let partyId: String
    let code: String
    let peerId: String
}

private struct WatchPartySyncReply: Decodable, Sendable {
    let stateVersion: Double
    let updatedAt: Double
    let applied: Bool?
    let duplicate: Bool?
}

private struct WatchPartyIceServer: Decodable, Sendable {
    let urls: IceURLs
    let username: String?
    let credential: String?

    enum IceURLs: Decodable, Sendable {
        case single(String)
        case multiple([String])

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let s = try? container.decode(String.self) { self = .single(s) }
            else { self = .multiple(try container.decode([String].self)) }
        }

        var asAny: Any {
            switch self {
            case .single(let s): s
            case .multiple(let list): list
            }
        }
    }

    var asDictionary: [String: Any] {
        var d: [String: Any] = ["urls": urls.asAny]
        if let username { d["username"] = username }
        if let credential { d["credential"] = credential }
        return d
    }
}

private struct WatchPartyIceReply: Decodable, Sendable {
    let iceServers: [WatchPartyIceServer]
}

// MARK: - WatchPartyStore

/// Coordinates platform-agnostic Watch Party playback sync, chat, and WebRTC voice across macOS, iOS, and Web.
@MainActor
@Observable
final class WatchPartyStore {
    static let shared = WatchPartyStore()
    static let webOrigin = "https://streamy.adityakinjawadekar.com"

    private(set) var party: WatchPartyRoom?
    private(set) var members: [WatchPartyMember] = []
    private(set) var queue: [WatchPartyQueueItem] = []
    private(set) var messages: [WatchPartyMessage] = []
    private(set) var savedRooms: [WatchPartySavedRoom] = []
    private(set) var isBusy = false
    private(set) var isReconnecting = false
    private(set) var disconnectedCode: String?
    private(set) var error: String?
    private(set) var queueBanner: String?
    /// Shows the Watch Party sheet/panel when opened by the user or a deep link.
    var isPresented = false
    /// Pending invite code captured from a `streamy://party/CODE` deep link.
    var pendingJoinCode: String?

    let voice = WatchPartyVoiceBridge()

    /// Fallback open-media hook (used by iOS RootView); macOS windows register per-window open + apply handlers.
    @ObservationIgnored var onOpenMedia: (@MainActor (_ url: URL, _ service: StreamingService?) -> Void)?
    @ObservationIgnored private var playbackHandlers: [String: (open: (@MainActor (_ url: URL, _ service: StreamingService?) -> Void)?, apply: @MainActor (_ playing: Bool, _ positionSec: Double, _ playbackRate: Double) -> Bool)] = [:]
    @ObservationIgnored private var handlerOrder: [String] = []
    @ObservationIgnored private var ownerHandlerID: String?
    @ObservationIgnored private var windowPlayingState: [String: Bool] = [:]

    func registerPlaybackHandler(
        id: String,
        open: (@MainActor (_ url: URL, _ service: StreamingService?) -> Void)? = nil,
        apply: @escaping @MainActor (_ playing: Bool, _ positionSec: Double, _ playbackRate: Double) -> Bool
    ) {
        playbackHandlers[id] = (open: open, apply: apply)
        if !handlerOrder.contains(id) { handlerOrder.append(id) }
        if ownerHandlerID == nil { ownerHandlerID = id }
    }

    func unregisterPlaybackHandler(id: String) {
        playbackHandlers.removeValue(forKey: id)
        handlerOrder.removeAll { $0 == id }
        windowPlayingState.removeValue(forKey: id)
        if ownerHandlerID == id {
            ownerHandlerID = handlerOrder.last
            netflixTitleNavigation = nil
            recentEpisodeEnd = nil
            cancelEpisodeAdvance()
            clearReportedPlayback()
        }
    }

    private func dispatchOpenMedia(url: URL, service: StreamingService?) {
        if let ownerID = ownerHandlerID, let open = playbackHandlers[ownerID]?.open {
            open(url, service)
            return
        }
        for id in handlerOrder.reversed() {
            if let open = playbackHandlers[id]?.open {
                ownerHandlerID = id
                open(url, service)
                return
            }
        }
        onOpenMedia?(url, service)
    }

    @discardableResult
    private func dispatchApplyPlayback(playing: Bool, positionSec: Double, playbackRate: Double) -> Bool {
        if let ownerID = ownerHandlerID, let entry = playbackHandlers[ownerID], entry.apply(playing, positionSec, playbackRate) {
            return true
        }
        // Match dispatchOpenMedia order (newest registered handler first).
        for id in handlerOrder.reversed() where id != ownerHandlerID {
            if let entry = playbackHandlers[id], entry.apply(playing, positionSec, playbackRate) {
                ownerHandlerID = id
                return true
            }
        }
        return false
    }

    private func clearReportedPlayback() {
        lastReportedURL = nil
        lastReportedPosition = nil
        lastReportedAt = .distantPast
        lastReportedPlaying = nil
        lastReportedDuration = 0
        isAdPlaying = false
        isBuffering = false
    }

    @ObservationIgnored private var activeCode: String?
    @ObservationIgnored private var stateSub: AnyCancellable?
    @ObservationIgnored private var messagesSub: AnyCancellable?
    @ObservationIgnored private var signalsSub: AnyCancellable?
    @ObservationIgnored private var savedRoomsSub: AnyCancellable?
    @ObservationIgnored private var lastAdvancedQueueItemID: String?
    @ObservationIgnored private var hadMatchingPartyPlayback = false
    @ObservationIgnored private var queueBannerTask: Task<Void, Never>?
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var driftTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var clockSamples: [Double] = []
    @ObservationIgnored private var clockSampleGeneration: Int?
    /// When `lastReportedPosition` arrived, so the drift loop can extrapolate between ~1 s player reports.
    @ObservationIgnored private var lastReportedAt: Date = .distantPast
    @ObservationIgnored private var lastAppliedVersion: Double = -1
    @ObservationIgnored private var pendingApplyPartyVersion: Double?
    @ObservationIgnored private var pendingApplySince: Date = .distantPast
    @ObservationIgnored private var lastOpenedMediaURL: String?
    @ObservationIgnored private var suppressLocalBroadcastUntil: Date = .distantPast
    @ObservationIgnored private var suppressedEchoPlaying: Bool?
    @ObservationIgnored private var lastIntentSerialBySource: [String: Int] = [:]
    @ObservationIgnored private var lastPendingApplyDispatchAt: Date = .distantPast
    @ObservationIgnored private var lastDriftSeekAt: Date = .distantPast
    @ObservationIgnored private var lastPlayPauseReconcileAt: Date = .distantPast
    @ObservationIgnored private var lastReportedIsLive = false
    private static let playbackSuppressionDuration: TimeInterval = 1.4
    private static let playbackSequenceKey = "watchPartyPlaybackSequence"
    @ObservationIgnored private var playbackSequence = UserDefaults.standard.integer(forKey: playbackSequenceKey)
    @ObservationIgnored private var lastReportedURL: URL?
    @ObservationIgnored private var lastReportedPosition: Double?
    @ObservationIgnored private var lastReportedPlaying: Bool?
    @ObservationIgnored private var lastReportedDuration: Double = 0
    @ObservationIgnored private var previousPartyMediaURL: URL?
    @ObservationIgnored private var netflixTitleNavigation: (titleID: String, sourceID: String?, episodeID: String?)?
    // Navigation can temporarily clear player telemetry between the two episodes.
    @ObservationIgnored private var recentEpisodeEnd: (id: String, at: Date, sourceID: String?)?
    @ObservationIgnored private var episodeAdvance: (id: String, mediaURL: String, title: String?, playing: Bool, position: Double, syncing: Bool)?
    @ObservationIgnored private var episodeAdvanceTask: Task<Void, Never>?
    @ObservationIgnored private var knownContentDuration: Double?
    @ObservationIgnored private var isAdPlaying = false
    @ObservationIgnored private var isBuffering = false
    @ObservationIgnored private var processedSignalOrder: [String] = []
    @ObservationIgnored private var processedSignalSet: Set<String> = []
    @ObservationIgnored private var attemptedAutoRejoin = false
    @ObservationIgnored private var voiceJoinToken = UUID()
    @ObservationIgnored private var voicePresenceConfirmed = false
    private static let voiceGenerationKey = "watchPartyVoiceGeneration"
    @ObservationIgnored private var voiceGeneration = UserDefaults.standard.integer(forKey: voiceGenerationKey)
    @ObservationIgnored private var voicePresenceTask: Task<Bool, Never>?
    @ObservationIgnored private var pendingOutboundSignals: [(toPeerId: String, kind: String, payload: String)] = []
    @ObservationIgnored private var outboundQueues: [String: [(kind: String, payload: String)]] = [:]
    @ObservationIgnored private var pendingIncomingSignals: [WatchPartySignal]?
    @ObservationIgnored private var incomingSignalTask: Task<Void, Never>?
    @ObservationIgnored private var incomingSignalAttempts: [String: Int] = [:]
    @ObservationIgnored private var retrySignalsTask: Task<Void, Never>?

    /// Unique per-installation peer ID so the same account on Mac + iOS + Web can join one party cleanly.
    let peerId: String = DeviceDirectory.thisDeviceID

    private init() {
        voice.onSignal = { [weak self] toPeerId, kind, payload in
            guard let self, let code = self.party?.code else { return }
            if !self.voicePresenceConfirmed {
                if self.voice.isJoined || self.voice.isJoining {
                    self.pendingOutboundSignals.append((toPeerId, kind, payload))
                    if self.pendingOutboundSignals.count > 100 { self.pendingOutboundSignals.removeFirst() }
                }
                return
            }
            self.enqueueSignal(code: code, toPeerId: toPeerId, kind: kind, payload: payload)
        }
        voice.onJoinedChanged = { [weak self] joined in
            guard let self else { return }
            if !joined {
                self.resetVoiceSignaling()
                if let code = self.party?.code, self.party?.isActive == true {
                    _ = self.enqueueVoicePresence(code: code, joined: false, muted: false)
                }
                return
            }
            guard self.voice.isJoined, self.voice.wantsVoice, let code = self.party?.code, self.party?.isActive == true else {
                self.voice.leave()
                return
            }
            let token = self.voiceJoinToken
            let presence = self.enqueueVoicePresence(code: code, joined: true, muted: self.voice.isMuted)
            Task { [weak self] in
                guard let self else { return }
                let ok = await presence.value
                guard token == self.voiceJoinToken, self.party?.code == code, self.party?.isActive == true else { return }
                if !ok {
                    self.voice.leave()
                    self.error = "Couldn't join voice right now. Try again."
                    return
                }
                self.voicePresenceConfirmed = true
                for signal in self.pendingOutboundSignals {
                    self.enqueueSignal(code: code, toPeerId: signal.toPeerId, kind: signal.kind, payload: signal.payload)
                }
                self.pendingOutboundSignals.removeAll()
                let voicePeers = self.members.filter { $0.voiceJoined && $0.peerId != self.peerId }.map(\.peerId)
                self.voice.setPeers(voicePeers)
                self.processIncomingSignals(code: code)
            }
        }
    }

    var isInParty: Bool { party != nil }

    var myMember: WatchPartyMember? { members.first { $0.peerId == peerId } }

    /// Host authority is per-device (`role == "host"`), matching backend authorization.
    var isHost: Bool {
        myMember?.isHost == true
    }

    var isRoomCreator: Bool {
        guard let party else { return false }
        if let subject = myMember?.subject, let creator = party.creatorSubject, !creator.isEmpty {
            return subject == creator
        }
        return isHost
    }

    var canControlPlayback: Bool {
        party?.isActive == true
    }

    var hasNextInQueue: Bool {
        guard let currentId = party?.currentQueueItemId,
              let idx = queue.firstIndex(where: { $0.id == currentId }) else { return false }
        return idx + 1 < queue.count
    }

    var nextQueueItem: WatchPartyQueueItem? {
        guard let currentId = party?.currentQueueItemId,
              let idx = queue.firstIndex(where: { $0.id == currentId }),
              idx + 1 < queue.count else { return nil }
        return queue[idx + 1]
    }

    var inviteURL: URL? {
        guard let code = party?.code else { return nil }
        return URL(string: "\(Self.webOrigin)/party/\(code)")
    }

    var deepLinkURL: URL? {
        guard let code = party?.code else { return nil }
        return URL(string: "streamy://party/\(code)")
    }

    var platformName: String {
        #if os(macOS)
        "macos"
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios"
        #endif
    }

    private var displayName: String {
        StreamyAccount.shared.user?.displayName ?? "Streamy User"
    }

    /// Server clock minus local clock (ms): the socket's RTT-compensated ping offset when available, else the
    /// coarse estimate from state replies.
    private var clockOffsetMs: Double {
        guard let client = AccountSync.shared.client else { return 0 }
        if client.hasClockSync { return client.clockOffsetMs }
        guard clockSampleGeneration == client.generation else { return 0 }
        return clockSamples.max() ?? 0
    }

    /// Server-clock-compensated target playback position right now.
    func expectedPositionSec(at now: Date = Date()) -> Double {
        guard let party else { return 0 }
        guard party.isPlaying else { return max(0, party.positionSec) }
        let serverNowMs = now.timeIntervalSince1970 * 1000.0 + clockOffsetMs
        let elapsedSec = max(0, (serverNowMs - party.updatedAt) / 1000.0)
        return max(0, party.positionSec + elapsedSec * max(0.25, party.playbackRate))
    }

    // MARK: - Platform-Specific Media Identity & Episode Matching

    func matchesPartyMedia(_ url: URL?) -> Bool {
        guard let party, let url, let partyURL = URL(string: party.mediaUrl), !party.mediaUrl.isEmpty else { return false }
        let serviceA = Self.serviceForURL(url)
        let serviceB = party.resolvedService ?? Self.serviceForURL(partyURL)
        if let idA = Self.mediaIdentity(for: url, service: serviceA),
           let idB = Self.mediaIdentity(for: partyURL, service: serviceB) {
            return idA == idB
        }
        // If one side has a specific platform video/episode identity and the other is on the same service
        // without a matching identity (e.g. browse/home or different route), do NOT treat them as the same video.
        if serviceA != nil || serviceB != nil {
            guard serviceA == serviceB else { return false }
            let pathA = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            let pathB = partyURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            return pathA == pathB
        }
        guard let hostA = url.host?.lowercased(), let hostB = partyURL.host?.lowercased() else { return false }
        let normHostA = hostA.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        let normHostB = hostB.replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        let pathA = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let pathB = partyURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        return normHostA == normHostB && pathA == pathB
    }

    private static func serviceForURL(_ url: URL) -> StreamingService? {
        guard let host = url.host else { return nil }
        return StreamingService.allCases.first { $0.owns(host: host) }
    }

    /// Canonical per-episode / per-video identity for each built-in streaming platform.
    private static func mediaIdentity(for url: URL, service: StreamingService?) -> String? {
        guard let service, url.scheme?.lowercased() == "https",
              let host = url.host, service.owns(host: host) else { return nil }
        switch service {
        case .youtube:
            return youtubeVideoID(from: url).map { "youtube:\($0)" }
        case .netflix:
            if let ep = netflixTitleID(from: url, kinds: ["watch"]) { return "netflix:watch/\(ep)" }
            if let title = netflixTitleID(from: url, kinds: ["title"]) { return "netflix:title/\(title)" }
            return nil
        case .primevideo:
            return primeVideoEpisodeID(from: url).map { "primevideo:\($0)" }
        case .jiohotstar:
            return providerTitleID(from: url, service: .jiohotstar).map { "jiohotstar:\($0)" }
        case .sonyliv:
            return sonyLIVEpisodeID(from: url).map { "sonyliv:\($0)" }
        case .zee5:
            return zee5EpisodeID(from: url).map { "zee5:\($0)" }
        case .fancode:
            return fancodeContentID(from: url).map { "fancode:\($0)" }
        default:
            let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            return path.isEmpty ? nil : "\(service.rawValue):\(path)"
        }
    }

    private static func primeVideoEpisodeID(from url: URL) -> String? {
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let gti = components.queryItems?.first(where: { $0.name.lowercased() == "gti" })?.value,
           !gti.isEmpty {
            return gti.lowercased()
        }
        let parts = Array(url.pathComponents.dropFirst())
        if let marker = parts.firstIndex(where: { ["detail", "dp", "watch"].contains($0.lowercased()) }) {
            let afterMarker = parts.suffix(from: parts.index(after: marker)).prefix { !$0.hasPrefix("ref=") }
            if let id = afterMarker.last, !id.isEmpty { return id.lowercased() }
            if marker > parts.startIndex { return parts[parts.index(before: marker)].lowercased() }
        }
        return nil
    }

    private static func sonyLIVEpisodeID(from url: URL) -> String? {
        let parts = url.pathComponents.dropFirst()
        guard let last = parts.last, !last.isEmpty else { return nil }
        // SonyLIV episode & movie URLs end with a numeric ID suffix, e.g. /shows/name-1700000123/ep-1-1000234567
        if last.count >= 6 && last.allSatisfy(\.isNumber) { return last }
        if let dash = last.lastIndex(of: "-") {
            let suffix = String(last[last.index(after: dash)...])
            if suffix.count >= 6 && suffix.allSatisfy(\.isNumber) { return suffix }
        }
        return nil
    }

    private static func zee5EpisodeID(from url: URL) -> String? {
        let parts = Array(url.pathComponents.dropFirst())
        guard let last = parts.last, !last.isEmpty else { return nil }
        let lowerPath = url.path.lowercased()
        let isContentRoute = lowerPath.contains("/details/") || lowerPath.contains("/watch/") ||
            lowerPath.contains("/episodes/") || lowerPath.contains("/movies/") ||
            last.hasPrefix("0-1-") || last.hasPrefix("0-0-") || last.hasPrefix("0-6-")
        guard isContentRoute else { return nil }
        return last.lowercased()
    }

    private static func fancodeContentID(from url: URL) -> String? {
        let parts = Array(url.pathComponents.dropFirst()).map { $0.lowercased() }
        guard parts.count >= 2, ["match", "video", "live", "highlights", "watch"].contains(parts[0]) else { return nil }
        return parts.joined(separator: "/")
    }

    private static func providerTitleID(from url: URL, service: StreamingService) -> String? {
        let parts = url.pathComponents.dropFirst()
        if service == .jiohotstar {
            return parts.reversed().first { $0.count >= 7 && $0.allSatisfy(\.isNumber) }
        }
        if service == .primevideo {
            return primeVideoEpisodeID(from: url)
        }
        return nil
    }

    private static func netflixTitleID(from url: URL?, kinds: [String] = ["watch", "title"]) -> String? {
        guard let url else { return nil }
        let host = (url.host ?? "").lowercased()
        guard host == "netflix.com" || host.hasSuffix(".netflix.com") else { return nil }
        let parts = url.pathComponents
        for kind in kinds {
            if let idx = parts.firstIndex(of: kind), idx + 1 < parts.count {
                let candidate = parts[idx + 1]
                if !candidate.isEmpty && candidate.allSatisfy(\.isNumber) { return candidate }
            }
        }
        return nil
    }

    /// Returns a canonical playable episode/video ID when `url` is a real playback page on `service`
    /// (never home/browse/search pages).
    private static func watchEpisodeID(_ url: URL?, service: StreamingService?) -> String? {
        guard let url, let service, url.scheme?.lowercased() == "https",
              let host = url.host, service.owns(host: host) else { return nil }
        switch service {
        case .netflix:
            return netflixTitleID(from: url, kinds: ["watch"])
        case .jiohotstar:
            // JioHotstar watch URLs end in /watch or contain a numeric episode ID under /shows/ or /movies/
            let parts = url.pathComponents.dropFirst().map { $0.lowercased() }
            guard parts.last == "watch" || parts.contains("shows") || parts.contains("movies") else { return nil }
            return providerTitleID(from: url, service: .jiohotstar)
        case .primevideo:
            return primeVideoEpisodeID(from: url)
        case .sonyliv:
            return sonyLIVEpisodeID(from: url)
        case .zee5:
            return zee5EpisodeID(from: url)
        case .fancode:
            return fancodeContentID(from: url)
        case .youtube:
            return youtubeVideoID(from: url)
        default:
            let path = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
            return path.isEmpty ? nil : path
        }
    }

    private static func youtubeVideoID(from url: URL) -> String? {
        let host = (url.host ?? "").lowercased()
        if host == "youtu.be" || host.hasSuffix(".youtu.be") {
            let id = url.pathComponents.dropFirst().first
            return (id?.isEmpty == false) ? id : nil
        }
        guard host == "youtube.com" || host.hasSuffix(".youtube.com") else { return nil }
        if let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
           let v = items.first(where: { $0.name == "v" })?.value, !v.isEmpty {
            return v
        }
        let parts = url.pathComponents.dropFirst()
        if let first = parts.first, ["shorts", "live", "embed"].contains(first), let id = parts.dropFirst().first, !id.isEmpty {
            return id
        }
        return nil
    }

    private static func isYouTubeShort(_ url: URL?) -> Bool {
        guard let url else { return false }
        let host = (url.host ?? "").lowercased()
        guard host == "youtube.com" || host.hasSuffix(".youtube.com") else { return false }
        return url.pathComponents.dropFirst().first?.lowercased() == "shorts"
    }

    /// True when the page reports an active ad (e.g. YouTube `.ad-showing`), or a short non-Shorts video (< 35s)
    /// plays during known long-form content (> 45s) or as a pre-roll while the party is past the clip's duration.
    private func isLikelyAd(url: URL?, duration: Double, isAd: Bool = false) -> Bool {
        if isAd { return true }
        guard !Self.isYouTubeShort(url), duration > 0, duration < 35 else { return false }
        if let contentDuration = knownContentDuration, contentDuration > 45 { return true }
        return knownContentDuration == nil && expectedPositionSec() > duration + 5
    }

    /// Immediately tears down voice and local party state when the user's account session ends.
    func teardownForSessionLoss() {
        resetVoiceSignaling()
        stopSubscriptions()
        stopSavedRoomsSubscription()
        voice.teardown()
        activeCode = nil
        party = nil
        members = []
        queue = []
        messages = []
        savedRooms = []
        disconnectedCode = nil
        isReconnecting = false
        attemptedAutoRejoin = false
        suppressLocalBroadcastUntil = .distantPast
        lastAppliedVersion = -1
        pendingApplyPartyVersion = nil
        lastOpenedMediaURL = nil
        previousPartyMediaURL = nil
        knownContentDuration = nil
        lastAdvancedQueueItemID = nil
        hadMatchingPartyPlayback = false
        lastIntentSerialBySource.removeAll()
        clearReportedPlayback()
        clockSamples.removeAll()
    }

    @discardableResult
    func handleDeepLink(_ url: URL) -> Bool {
        let code: String?
        if url.scheme?.lowercased() == "streamy", url.host?.lowercased() == "party" {
            code = url.pathComponents.dropFirst().first
        } else if url.host?.lowercased() == "streamy.adityakinjawadekar.com",
                  url.pathComponents.count >= 3,
                  url.pathComponents[1].lowercased() == "party" {
            code = url.pathComponents[2]
        } else {
            code = nil
        }
        guard let raw = code?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(), raw.count == 6 else {
            return false
        }
        pendingJoinCode = raw
        isPresented = true
        if StreamyAccount.shared.user != nil {
            Task { await joinParty(code: raw) }
        }
        return true
    }

    // MARK: - Saved Rooms & Persistent Lifecycle

    func startSavedRoomsSubscription() {
        guard savedRoomsSub == nil, let client = AccountSync.shared.client, StreamyAccount.shared.user != nil else { return }
        savedRoomsSub = client.subscribe(to: "watchParty:myRooms", args: [:], onUpdate: { [weak self] (rooms: [WatchPartySavedRoom]) in
            self?.savedRooms = rooms
        }, onError: { [weak self] _ in
            self?.savedRoomsSub = nil
        })
    }

    func stopSavedRoomsSubscription() {
        savedRoomsSub?.cancel()
        savedRoomsSub = nil
    }

    func refreshSavedRooms() async {
        guard let client = AccountSync.shared.client, StreamyAccount.shared.user != nil else {
            savedRooms = []
            return
        }
        startSavedRoomsSubscription()
        if let rooms: [WatchPartySavedRoom] = try? await client.call("watchParty:myRooms", args: [:]) {
            savedRooms = rooms
        }
    }

    private func showQueueBanner(_ text: String) {
        queueBanner = text
        queueBannerTask?.cancel()
        queueBannerTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.queueBanner = nil
        }
    }

    // MARK: - Party lifecycle

    func createParty(
        name: String = "",
        title: String = "",
        mediaUrl: String = "",
        service: StreamingService? = nil,
        posterUrl: String? = nil,
        positionSec: Double = 0,
        isPlaying: Bool = false,
        allowParticipantControl: Bool = true
    ) async {
        guard let client = AccountSync.shared.client, StreamyAccount.shared.user != nil else {
            error = "Sign in to your Streamy account to start a Watch Party."
            return
        }
        if isInParty { await leaveParty() }
        isBusy = true
        error = nil
        disconnectedCode = nil
        defer { isBusy = false }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = mediaUrl.trimmingCharacters(in: .whitespacesAndNewlines)

        var args: [String: Any] = [
            "peerId": peerId,
            "displayName": displayName,
            "platform": platformName,
            "positionSec": max(0, positionSec),
            "isPlaying": trimmedURL.isEmpty ? false : isPlaying,
            "allowParticipantControl": allowParticipantControl,
        ]
        if !trimmedName.isEmpty { args["name"] = trimmedName }
        if !trimmedTitle.isEmpty { args["title"] = trimmedTitle }
        if !trimmedURL.isEmpty {
            args["mediaUrl"] = trimmedURL
            if let service { args["service"] = service.rawValue }
            if let posterUrl, !posterUrl.isEmpty { args["posterUrl"] = posterUrl }
        }

        do {
            let reply: WatchPartyJoinReply = try await client.call("watchParty:create", args: args)
            activeCode = reply.code
            attemptedAutoRejoin = false
            lastOpenedMediaURL = trimmedURL.isEmpty ? nil : trimmedURL
            lastAppliedVersion = -1
            pendingApplyPartyVersion = nil
            lastAdvancedQueueItemID = nil
            lastIntentSerialBySource.removeAll()
            startSubscriptions(code: reply.code)
            startSavedRoomsSubscription()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func joinParty(code rawCode: String) async {
        let code = rawCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard code.count == 6 else {
            error = "Enter a 6-character Watch Party code."
            return
        }
        guard let client = AccountSync.shared.client, StreamyAccount.shared.user != nil else {
            error = "Sign in to your Streamy account to join a Watch Party."
            return
        }
        // Reopening an invite for an already-live party opens the existing session without resetting voice;
        // never skip when subscriptions are stopped or auto-rejoining after membership loss.
        if let existing = party, existing.code == code, existing.isActive, stateSub != nil, !isReconnecting {
            pendingJoinCode = nil
            isPresented = true
            return
        }
        if let existing = activeCode, existing != code {
            await leaveParty()
        }
        isBusy = true
        error = nil
        disconnectedCode = nil
        defer { isBusy = false }

        do {
            let reply: WatchPartyJoinReply = try await client.call("watchParty:join", args: [
                "code": code,
                "peerId": peerId,
                "displayName": displayName,
                "platform": platformName,
            ])
            pendingJoinCode = nil
            activeCode = reply.code
            attemptedAutoRejoin = false
            lastOpenedMediaURL = nil
            lastAppliedVersion = -1
            pendingApplyPartyVersion = nil
            lastAdvancedQueueItemID = nil
            lastIntentSerialBySource.removeAll()
            startSubscriptions(code: reply.code)
            startSavedRoomsSubscription()
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Starts or joins the live Watch Party bound to a Shared Watchlist, optionally starting on a specific item.
    func startLiveWatchlist(watchlistId: String, itemId: String? = nil) async {
        guard let client = AccountSync.shared.client, StreamyAccount.shared.user != nil else {
            error = "Sign in to your Streamy account to start a Watch Party."
            return
        }
        if let existing = party, existing.watchlistId == watchlistId, existing.isActive, stateSub != nil, !isReconnecting {
            isPresented = true
            if let itemId {
                await playQueueItem(itemId)
            }
            return
        }
        if isInParty { await leaveParty() }
        isBusy = true
        error = nil
        disconnectedCode = nil
        isPresented = true
        defer { isBusy = false }

        var args: [String: Any] = [
            "watchlistId": watchlistId,
            "peerId": peerId,
            "displayName": displayName,
            "platform": platformName,
        ]
        if let itemId { args["itemId"] = itemId }

        do {
            let reply: WatchPartyJoinReply = try await client.call("watchlist:startLive", args: args)
            activeCode = reply.code
            attemptedAutoRejoin = false
            lastOpenedMediaURL = nil
            lastAppliedVersion = -1
            pendingApplyPartyVersion = nil
            lastAdvancedQueueItemID = nil
            lastIntentSerialBySource.removeAll()
            startSubscriptions(code: reply.code)
            startSavedRoomsSubscription()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func leaveParty() async {
        let currentCode = activeCode ?? party?.code
        resetVoiceSignaling()
        let pendingPresence = voicePresenceTask
        stopSubscriptions()
        voice.teardown()
        activeCode = nil
        party = nil
        members = []
        queue = []
        messages = []
        disconnectedCode = nil
        isReconnecting = false
        lastAppliedVersion = -1
        pendingApplyPartyVersion = nil
        lastOpenedMediaURL = nil
        previousPartyMediaURL = nil
        knownContentDuration = nil
        lastAdvancedQueueItemID = nil
        attemptedAutoRejoin = false
        suppressLocalBroadcastUntil = .distantPast
        clearReportedPlayback()
        clockSamples.removeAll()
        error = nil

        if let currentCode, let client = AccountSync.shared.client {
            _ = await pendingPresence?.value
            try? await client.callVoid("watchParty:leave", args: ["code": currentCode, "peerId": peerId])
        }
    }

    func endParty() async {
        guard let code = party?.code, let client = AccountSync.shared.client else { return }
        do {
            try await client.callVoid("watchParty:deleteRoom", args: ["code": code, "peerId": peerId])
            await leaveParty()
        } catch {
            self.error = error.localizedDescription
        }
    }

    func renameRoom(_ newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let code = party?.code, let client = AccountSync.shared.client else { return }
        do {
            try await client.callVoid("watchParty:renameRoom", args: ["code": code, "peerId": peerId, "name": trimmed])
        } catch {
            self.error = error.localizedDescription
        }
    }

    func forgetRoom(code: String) async {
        guard let client = AccountSync.shared.client else { return }
        if party?.code == code { await leaveParty() }
        do {
            try await client.callVoid("watchParty:forgetRoom", args: ["code": code])
            savedRooms.removeAll { $0.code == code }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func deleteRoom(code: String) async {
        guard let client = AccountSync.shared.client else { return }
        let wasActive = party?.code == code
        do {
            var args: [String: Any] = ["code": code]
            if wasActive { args["peerId"] = peerId }
            try await client.callVoid("watchParty:deleteRoom", args: args)
            savedRooms.removeAll { $0.code == code }
            if wasActive { await leaveParty() }
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: - Shared Multi-Platform Queue

    @discardableResult
    func addToQueue(
        code targetCode: String? = nil,
        title: String,
        mediaUrl: String,
        service: StreamingService? = nil,
        posterUrl: String? = nil,
        playNow: Bool = false
    ) async -> Bool {
        guard let client = AccountSync.shared.client, StreamyAccount.shared.user != nil else {
            error = "Sign in to your Streamy account first."
            return false
        }
        let code = (targetCode ?? party?.code ?? savedRooms.first?.code ?? "").trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard code.count == 6 else {
            error = "Create or join a Watch Party room first."
            return false
        }
        let trimmedURL = mediaUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return false }
        let resolvedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (URL(string: trimmedURL)?.host ?? "Video")
            : title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSvc = service ?? URL(string: trimmedURL).flatMap { url in
            url.host.flatMap { host in StreamingService.allCases.first { $0.owns(host: host) } }
        }

        var args: [String: Any] = [
            "code": code,
            "title": resolvedTitle,
            "mediaUrl": trimmedURL,
            "playNow": playNow,
        ]
        if party?.code == code {
            args["peerId"] = peerId
        }
        if let resolvedSvc { args["service"] = resolvedSvc.rawValue }
        if let posterUrl, !posterUrl.isEmpty { args["posterUrl"] = posterUrl }

        do {
            let _: WatchPartyQueueItem = try await client.call("watchParty:addToQueue", args: args)
            let roomName = (party?.code == code ? party?.displayName : savedRooms.first(where: { $0.code == code })?.name) ?? code
            showQueueBanner(playNow ? "Playing in \(roomName)" : "Added to \(roomName)")
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func playQueueItem(_ itemId: String) async {
        guard let code = party?.code, let client = AccountSync.shared.client else { return }
        do {
            try await client.callVoid("watchParty:playQueueItem", args: ["code": code, "peerId": peerId, "itemId": itemId])
        } catch {
            self.error = error.localizedDescription
        }
    }

    func removeFromQueue(_ itemId: String) async {
        guard let code = party?.code, let client = AccountSync.shared.client else { return }
        do {
            try await client.callVoid("watchParty:removeFromQueue", args: ["code": code, "peerId": peerId, "itemId": itemId])
        } catch {
            self.error = error.localizedDescription
        }
    }

    func reorderQueue(_ itemIds: [String]) async {
        guard let code = party?.code, let client = AccountSync.shared.client else { return }
        do {
            try await client.callVoid("watchParty:reorderQueue", args: ["code": code, "peerId": peerId, "itemIds": itemIds])
        } catch {
            self.error = error.localizedDescription
        }
    }

    func moveQueueItem(id: String, offset: Int) async {
        guard let idx = queue.firstIndex(where: { $0.id == id }) else { return }
        let dest = idx + offset
        guard dest >= 0, dest < queue.count else { return }
        var ids = queue.map(\.id)
        let moved = ids.remove(at: idx)
        ids.insert(moved, at: dest)
        await reorderQueue(ids)
    }

    func advanceQueue(fromItemId: String? = nil) async {
        guard let code = party?.code, let client = AccountSync.shared.client else { return }
        var args: [String: Any] = ["code": code, "peerId": peerId]
        if let fromItemId { args["fromItemId"] = fromItemId }
        do {
            try await client.callVoid("watchParty:advanceQueue", args: args)
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: - Playback sync

    private func cancelEpisodeAdvance() {
        episodeAdvanceTask?.cancel()
        episodeAdvanceTask = nil
        episodeAdvance = nil
    }

    func reportLocalPlaybackPage(_ url: URL?, sourceID: String?) {
        guard sourceID == nil || ownerHandlerID == sourceID else { return }
        // The host can already be on the title page before the room subscription starts.
        let netflixEpisodeID = Self.watchEpisodeID(url, service: .netflix)
        if netflixEpisodeID == nil, let titleID = Self.netflixTitleID(from: url, kinds: ["title"]) {
            netflixTitleNavigation = (titleID, sourceID, nil)
        } else if let netflixEpisodeID, var navigation = netflixTitleNavigation, navigation.sourceID == sourceID,
                  navigation.episodeID == nil || navigation.episodeID == netflixEpisodeID {
            navigation.episodeID = netflixEpisodeID
            netflixTitleNavigation = navigation
        } else {
            netflixTitleNavigation = nil
        }

        guard party?.isActive == true else { return }
        let episodeID = Self.watchEpisodeID(url, service: party?.resolvedService)
        if let episodeAdvance, episodeAdvance.id != episodeID { cancelEpisodeAdvance() }
        if episodeID == nil { recentEpisodeEnd = nil }
    }

    private func considerEpisodeAdvance(
        url: URL, title: String?, playing: Bool, position: Double, sourceID: String?, roomNetflixTitleID: String?, party: WatchPartyRoom
    ) {
        guard let service = party.resolvedService, let episodeID = Self.watchEpisodeID(url, service: service) else { return }
        let reportedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        let episodeTitle = reportedTitle.flatMap { $0.isEmpty || service.matchesCatalogProvider($0) ? nil : $0 }
        let startsNetflixWatch = roomNetflixTitleID != nil && netflixTitleNavigation?.titleID == roomNetflixTitleID &&
            netflixTitleNavigation?.sourceID == sourceID && netflixTitleNavigation?.episodeID == episodeID
        let mediaURL = startsNetflixWatch ? "https://www.netflix.com/watch/\(episodeID)" : url.absoluteString
        if let pending = episodeAdvance, pending.id == episodeID {
            episodeAdvance = (episodeID, mediaURL, episodeTitle ?? pending.title, playing, position, pending.syncing)
            return
        }
        let recentEnd = recentEpisodeEnd
        recentEpisodeEnd = nil
        if !startsNetflixWatch {
            let currentPartyEpisodeID = Self.watchEpisodeID(URL(string: party.mediaUrl), service: service)
            let prevEpisodeID = Self.watchEpisodeID(previousPartyMediaURL, service: service)
            // Must be a genuinely different episode/video on the same platform, not the one we just left.
            guard episodeID != currentPartyEpisodeID, episodeID != prevEpisodeID else { return }
            let endedNaturally = recentEnd != nil && recentEnd?.sourceID == sourceID &&
                Date().timeIntervalSince(recentEnd!.at) <= 45 &&
                recentEnd?.id == currentPartyEpisodeID
            // Allow advancing either after natural episode end OR when the user clicks "Next Episode"
            // mid-episode after having actively watched the party's current episode in this window.
            guard endedNaturally || (hadMatchingPartyPlayback && (playing || position < 15)) else { return }
        }

        episodeAdvance = (episodeID, mediaURL, episodeTitle, playing, position, false)
        episodeAdvanceTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(startsNetflixWatch ? 1.2 : 1.5))
            guard !Task.isCancelled, let self else { return }
            defer { if !Task.isCancelled { self.episodeAdvanceTask = nil } }
            guard let current = self.party, current.isActive,
                  current.id == party.id, current.mediaUrl == party.mediaUrl,
                  let next = self.episodeAdvance, next.id == episodeID else { return }
            self.episodeAdvance?.syncing = true
            let synced = await self.syncPlayback(isPlaying: next.playing, positionSec: next.position, playbackRate: current.playbackRate,
                                                 title: next.title ?? current.title, mediaUrl: next.mediaURL, service: service)
            if !synced && !Task.isCancelled {
                self.episodeAdvance = nil
                self.recentEpisodeEnd = recentEnd
            }
        }
    }

    @discardableResult
    func syncPlayback(
        isPlaying: Bool,
        positionSec: Double,
        playbackRate: Double = 1.0,
        title: String? = nil,
        mediaUrl: String? = nil,
        service: StreamingService? = nil,
        posterUrl: String? = nil,
        baseVersion: Double? = nil,
        applyLocally: Bool = false
    ) async -> Bool {
        guard let party, canControlPlayback, let client = AccountSync.shared.client else { return false }
        let code = party.code
        playbackSequence += 1
        let sequence = playbackSequence
        UserDefaults.standard.set(sequence, forKey: Self.playbackSequenceKey)
        let clampedRate = min(4.0, max(0.25, playbackRate))
        var args: [String: Any] = [
            "code": code,
            "peerId": peerId,
            "isPlaying": isPlaying,
            "positionSec": max(0, positionSec),
            "playbackRate": clampedRate,
            "baseVersion": baseVersion ?? party.stateVersion,
            "actionId": UUID().uuidString,
            "clientSeq": sequence,
        ]
        if let title { args["title"] = title }
        if let mediaUrl { args["mediaUrl"] = mediaUrl }
        if let service { args["service"] = service.rawValue }
        if let posterUrl { args["posterUrl"] = posterUrl }
        args["clientUpdatedAt"] = Int64((Date().timeIntervalSince1970 * 1000.0 + clockOffsetMs).rounded())

        suppressLocalBroadcastUntil = Date().addingTimeInterval(Self.playbackSuppressionDuration)
        suppressedEchoPlaying = isPlaying
        do {
            let reply: WatchPartySyncReply
            do {
                reply = try await client.callFast("watchParty:syncPlayback", args: args)
            } catch let failure as StreamyBackendClient.BackendError
                where ["Invalid arguments.", "Unexpected actionId.", "Unexpected clientSeq."].contains(failure.message) {
                guard self.party?.code == code, sequence == playbackSequence else { return false }
                args.removeValue(forKey: "actionId")
                args.removeValue(forKey: "clientSeq")
                reply = try await client.callFast("watchParty:syncPlayback", args: args, retryOnNoReply: false)
            }
            guard let currentParty = self.party, currentParty.code == code, sequence == playbackSequence else { return reply.applied != false }
            if reply.applied != false {
                let isStillCurrent = reply.stateVersion >= currentParty.stateVersion && reply.stateVersion > lastAppliedVersion
                guard reply.duplicate != true || isStillCurrent,
                      reply.stateVersion >= currentParty.stateVersion else { return true }
                lastAppliedVersion = max(lastAppliedVersion, reply.stateVersion)
                if applyLocally {
                    if isAdPlaying || isBuffering || !matchesPartyMedia(lastReportedURL) || !dispatchApplyPlayback(playing: isPlaying, positionSec: max(0, positionSec), playbackRate: clampedRate) {
                        pendingApplyPartyVersion = reply.stateVersion
                        pendingApplySince = Date()
                    }
                }
            } else {
                suppressLocalBroadcastUntil = .distantPast
                suppressedEchoPlaying = nil
                pendingApplyPartyVersion = currentParty.stateVersion
                pendingApplySince = Date()
                if applyLocally { self.error = "Playback was updated by someone else. Try again." }
            }
            return reply.applied != false
        } catch {
            guard !Task.isCancelled, self.party?.code == code, sequence == playbackSequence else { return false }
            suppressLocalBroadcastUntil = .distantPast
            self.error = error.localizedDescription
            return false
        }
    }

    /// Clears playback telemetry when the owning window navigates away or closes its video player.
    func reportLocalPlaybackEnded(sourceID: String? = nil) {
        if let sourceID { windowPlayingState.removeValue(forKey: sourceID) }
        if let sourceID, let ownerID = ownerHandlerID, ownerID != sourceID { return }
        clearReportedPlayback()
    }

    /// Called by Mac/iOS video controllers as playback progresses; updates telemetry and pushes user-driven state changes.
    func reportLocalPlayback(url: URL?, title: String? = nil, playing: Bool, position: Double, duration: Double = 0, isAd: Bool = false, buffering: Bool = false, isLive: Bool = false, intentSerial: Int? = nil, sourceID: String? = nil) {
        // Always update the intent baseline first (before early returns) so stale pre-join/ad/off-page
        // increments can never leak into the first post-join or post-ad report.
        let intentKey = sourceID ?? "default"
        let hasExplicitIntent: Bool
        if let intentSerial {
            let prev = lastIntentSerialBySource[intentKey]
            lastIntentSerialBySource[intentKey] = intentSerial
            hasExplicitIntent = prev != nil && intentSerial > prev!
        } else {
            hasExplicitIntent = false
        }

        guard let party, party.isActive else { return }

        let roomNetflixTitleID = Self.netflixTitleID(from: URL(string: party.mediaUrl), kinds: ["title"])
        let isNetflixWatchFromTitleRoom = roomNetflixTitleID != nil && Self.watchEpisodeID(url, service: .netflix) != nil
        let urlMatches = !isNetflixWatchFromTitleRoom && matchesPartyMedia(url)
        let reportIsAd = urlMatches && isLikelyAd(url: url, duration: duration, isAd: isAd)

        // Multi-window macOS ownership: hand ownership to another matching non-ad window only when no owner is set,
        // the owner no longer shows party media, or the non-owner transitions from paused to playing on real content.
        if let sourceID {
            let prevWindowPlaying = windowPlayingState[sourceID]
            if urlMatches && !reportIsAd {
                windowPlayingState[sourceID] = playing
                let ownerCleared = (ownerHandlerID == nil || (!matchesPartyMedia(lastReportedURL) && !isAdPlaying))
                let nonOwnerTransitionedToPlay = (ownerHandlerID != sourceID && prevWindowPlaying == false && playing && lastReportedPlaying == false && !isAdPlaying)
                if ownerCleared || nonOwnerTransitionedToPlay {
                    if ownerHandlerID != sourceID {
                        netflixTitleNavigation = nil
                        recentEpisodeEnd = nil
                        cancelEpisodeAdvance()
                    }
                    ownerHandlerID = sourceID
                }
            } else if !urlMatches {
                windowPlayingState.removeValue(forKey: sourceID)
            }
            if let ownerID = ownerHandlerID, ownerID != sourceID {
                return
            }
        }

        reportLocalPlaybackPage(url, sourceID: sourceID)
        guard urlMatches else {
            if let url, duration.isFinite, duration > 0, position.isFinite,
               !isLikelyAd(url: url, duration: duration, isAd: isAd) {
                considerEpisodeAdvance(url: url, title: title, playing: playing, position: position, sourceID: sourceID,
                                       roomNetflixTitleID: roomNetflixTitleID, party: party)
            }
            clearReportedPlayback()
            return
        }

        if !isAd && duration > 45 {
            knownContentDuration = max(knownContentDuration ?? 0, duration)
        }
        // Keep isAdPlaying latched until non-ad content reports (so even a paused ad stays protected).
        if reportIsAd {
            recentEpisodeEnd = nil
            isAdPlaying = true
            return
        }
        isAdPlaying = false
        isBuffering = buffering
        hadMatchingPartyPlayback = true

        lastReportedURL = url
        lastReportedPosition = position
        lastReportedAt = Date()
        lastReportedPlaying = playing
        lastReportedDuration = duration
        lastReportedIsLive = isLive

        if let episodeID = Self.watchEpisodeID(url, service: party.resolvedService) {
            let nearEnd = playing && position.isFinite && duration.isFinite && duration > 60 &&
                position / duration >= 0.85 && duration - position <= max(180, 0.1 * duration)
            recentEpisodeEnd = nearEnd ? (episodeID, lastReportedAt, sourceID) : nil
        }
        guard !buffering || hasExplicitIntent else { return }

        let expected = expectedPositionSec()

        // A verified user action (Play/Pause/Seek) always takes precedence over a pending remote apply.
        if hasExplicitIntent {
            pendingApplyPartyVersion = nil
            suppressLocalBroadcastUntil = .distantPast
            suppressedEchoPlaying = nil
        }

        // If a remote update arrived before the player finished loading (or hasn't settled yet),
        // keep applying it until the player confirms matching play/pause & position.
        // After 10s, accept a play/pause match alone so a slightly different cut/duration never seeks forever.
        if let pendingVersion = pendingApplyPartyVersion, pendingVersion == party.stateVersion {
            let posMatches = isLive || abs(position - expected) <= 1.8
            let timedOut = Date().timeIntervalSince(pendingApplySince) >= 10.0
            if playing == party.isPlaying && (posMatches || timedOut) {
                lastAppliedVersion = max(lastAppliedVersion, pendingVersion)
                pendingApplyPartyVersion = nil
            } else if Date().timeIntervalSince(lastPendingApplyDispatchAt) >= 1.2 {
                lastPendingApplyDispatchAt = Date()
                _ = dispatchApplyPlayback(playing: party.isPlaying, positionSec: expected, playbackRate: party.playbackRate)
            }
            return
        }

        guard canControlPlayback else { return }

        // Auto-advance to the next queued video when the current video finishes.
        if !playing, duration.isFinite, duration > 5, position.isFinite, duration - position <= 1.5,
           let currentId = party.currentQueueItemId, hasNextInQueue, lastAdvancedQueueItemID != currentId {
            lastAdvancedQueueItemID = currentId
            Task { await advanceQueue(fromItemId: currentId) }
            return
        }

        // When the page reports `intentSerial`, ONLY broadcast on real user intent.
        // Non-user changes (buffering stalls, join autoplay, remote command echoes) converge locally via reconcileDrift.
        if intentSerial != nil {
            guard hasExplicitIntent else { return }
        } else {
            if Date() < suppressLocalBroadcastUntil {
                if suppressedEchoPlaying == nil || playing == suppressedEchoPlaying {
                    return
                }
                suppressLocalBroadcastUntil = .distantPast
                suppressedEchoPlaying = nil
            }
        }

        let playChanged = (playing != party.isPlaying)
        let seekJumped = !isLive && abs(position - expected) > 1.2
        if hasExplicitIntent || playChanged || seekJumped {
            Task {
                await syncPlayback(
                    isPlaying: playing,
                    positionSec: isLive ? 0 : position,
                    playbackRate: party.playbackRate,
                    baseVersion: party.stateVersion
                )
            }
        }
    }

    func openPartyMediaInPlayer() {
        guard let party, let url = URL(string: party.mediaUrl), url.scheme?.lowercased() == "https" else { return }
        lastOpenedMediaURL = party.mediaUrl
        knownContentDuration = nil
        pendingApplyPartyVersion = party.stateVersion
        pendingApplySince = Date()
        dispatchOpenMedia(url: url, service: party.resolvedService)
    }

    // MARK: - Chat

    @discardableResult
    func sendMessage(_ body: String, kind: String = "chat") async -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let code = party?.code, party?.isActive == true, let client = AccountSync.shared.client else { return false }
        do {
            try await client.callFastVoid("watchParty:sendMessage", args: [
                "code": code,
                "peerId": peerId,
                "body": String(trimmed.prefix(500)),
                "kind": kind,
                "actionId": UUID().uuidString,
            ])
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    // MARK: - Voice Call

    func joinVoice() async {
        guard let party, party.isActive else { return }
        let code = party.code
        let token = UUID()
        voiceJoinToken = token
        voicePresenceConfirmed = false
        let iceServers = await fetchIceServers()
        // Revalidate room and join token after async ICE fetch in case user left or room ended.
        guard token == voiceJoinToken, let current = self.party, current.code == code, current.isActive else { return }
        // Presence is published ONLY after the bridge reports joined (via voice.onJoinedChanged); peers activate after confirmation.
        voice.join(peerId: peerId, iceServers: iceServers)
    }

    func leaveVoice() async {
        let wasJoined = voice.isJoined
        resetVoiceSignaling()
        voice.leave(notify: false)
        guard wasJoined, let code = party?.code else { return }
        _ = await enqueueVoicePresence(code: code, joined: false, muted: false).value
    }

    func toggleMute() async {
        let next = !voice.isMuted
        voice.setMuted(next)
        guard let code = party?.code, voice.isJoined else { return }
        _ = await enqueueVoicePresence(code: code, joined: true, muted: next, muteOnly: true).value
    }

    private func resetVoiceSignaling() {
        voiceJoinToken = UUID()
        voicePresenceConfirmed = false
        pendingOutboundSignals.removeAll()
        outboundQueues.removeAll()
        incomingSignalTask?.cancel()
        incomingSignalTask = nil
        retrySignalsTask?.cancel()
        retrySignalsTask = nil
        incomingSignalAttempts.removeAll()
        pendingIncomingSignals = nil
        processedSignalOrder.removeAll()
        processedSignalSet.removeAll()
    }

    private func enqueueVoicePresence(code: String, joined: Bool, muted: Bool, muteOnly: Bool = false) -> Task<Bool, Never> {
        voiceGeneration += 1
        let voiceGen = voiceGeneration
        UserDefaults.standard.set(voiceGen, forKey: Self.voiceGenerationKey)
        let previous = voicePresenceTask
        let token = voiceJoinToken
        let client = AccountSync.shared.client
        let task = Task { [weak self] in
            _ = await previous?.value
            guard let self, let client else { return false }
            if joined && (self.voiceJoinToken != token || self.party?.code != code) { return false }
            var args: [String: Any] = [
                "code": code, "peerId": self.peerId, "voiceJoined": joined, "voiceMuted": muted, "voiceGen": voiceGen,
            ]
            if muteOnly { args["muteOnly"] = true }
            do {
                try await client.callFastVoid("watchParty:setVoiceState", args: args, retryOnNoReply: true)
                return true
            } catch let failure as StreamyBackendClient.BackendError
                where muteOnly && ["Invalid arguments.", "Unexpected muteOnly."].contains(failure.message) {
                // Keep the local mute state when the backend cannot apply a mute-only update.
                return true
            } catch {
                return false
            }
        }
        voicePresenceTask = task
        return task
    }

    private func fetchIceServers() async -> [[String: Any]]? {
        guard let client = AccountSync.shared.client else { return nil }
        do {
            let reply: WatchPartyIceReply = try await client.call("watchParty:getIceServers")
            let mapped = reply.iceServers.map(\.asDictionary)
            return mapped.isEmpty ? nil : mapped
        } catch {
            return nil
        }
    }

    private func enqueueSignal(code: String, toPeerId: String, kind: String, payload: String) {
        let needsSender = outboundQueues[toPeerId] == nil
        outboundQueues[toPeerId, default: []].append((kind, payload))
        guard needsSender else { return }
        let token = voiceJoinToken
        Task { [weak self] in
            guard let self else { return }
            defer {
                if self.voiceJoinToken == token { self.outboundQueues.removeValue(forKey: toPeerId) }
            }
            guard let client = AccountSync.shared.client else { return }
            while self.voiceJoinToken == token, self.party?.code == code, self.voicePresenceConfirmed,
                  self.outboundQueues[toPeerId]?.isEmpty == false {
                guard let signal = self.outboundQueues[toPeerId]?.removeFirst() else { break }
                try? await client.callFastVoid("watchParty:sendSignal", args: [
                    "code": code,
                    "fromPeerId": self.peerId,
                    "toPeerId": toPeerId,
                    "kind": signal.kind,
                    "payload": signal.payload,
                    "actionId": UUID().uuidString,
                ])
            }
        }
    }

    // MARK: - Subscriptions

    private func startSubscriptions(code: String) {
        stopSubscriptions()
        guard let client = AccountSync.shared.client else { return }

        stateSub = client.subscribe(to: "watchParty:state", args: ["code": code, "peerId": peerId], onUpdate: { [weak self] (reply: WatchPartyStateReply?) in
            self?.handleStateReply(reply, subscribedCode: code)
        }, onError: { [weak self] _ in
            self?.scheduleResubscribe(code: code)
        })

        messagesSub = client.subscribe(to: "watchParty:messages", args: ["code": code, "peerId": peerId], onUpdate: { [weak self] (list: [WatchPartyMessage]) in
            self?.messages = list
        }, onError: { [weak self] _ in
            self?.scheduleResubscribe(code: code)
        })

        signalsSub = client.subscribe(to: "watchParty:signals", args: ["code": code, "peerId": peerId], onUpdate: { [weak self] (signals: [WatchPartySignal]) in
            guard let self, self.activeCode == code else { return }
            self.pendingIncomingSignals = signals
            self.processIncomingSignals(code: code)
        }, onError: { [weak self] _ in
            self?.scheduleResubscribe(code: code)
        })

        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled, let self, let activeCode = self.party?.code, self.party?.isActive == true,
                      let client = AccountSync.shared.client else { continue }
                self.processIncomingSignals(code: activeCode)
                var args: [String: Any] = ["code": activeCode, "peerId": self.peerId]
                if !self.isAdPlaying, self.matchesPartyMedia(self.lastReportedURL),
                   let pos = self.lastReportedPosition, let playing = self.lastReportedPlaying, let party = self.party {
                    let elapsed = max(0, Date().timeIntervalSince(self.lastReportedAt))
                    let rate = playing && !self.isBuffering ? party.playbackRate : 0
                    let estimate = pos + elapsed * rate
                    args["reportedPositionSec"] = self.lastReportedDuration > 0 ? min(estimate, self.lastReportedDuration) : estimate
                    args["reportedPlaying"] = playing
                }
                // Transient network/auth errors are ignored here; actual membership loss is caught by the reactive `state` nil reply.
                try? await client.callVoid("watchParty:heartbeat", args: args)
            }
        }

        // Drift reconciliation every 500 ms while matching media is loaded: hard-seek only when drift > 1.5s.
        driftTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled, let self else { continue }
                self.reconcileDrift()
            }
        }
    }

    private func reconcileDrift() {
        guard let party, party.isActive else { return }
        guard !isAdPlaying, !isBuffering,
              matchesPartyMedia(lastReportedURL),
              !isLikelyAd(url: lastReportedURL, duration: lastReportedDuration),
              let reportedPos = lastReportedPosition,
              let localPlaying = lastReportedPlaying,
              Date() >= suppressLocalBroadcastUntil else { return }

        // Reconcile play/pause mismatches (at most once per 2s) so a peer never stays stuck in the wrong state.
        if localPlaying != party.isPlaying {
            guard Date().timeIntervalSince(lastPlayPauseReconcileAt) >= 2.0 else { return }
            lastPlayPauseReconcileAt = Date()
            _ = dispatchApplyPlayback(playing: party.isPlaying, positionSec: expectedPositionSec(), playbackRate: party.playbackRate)
            return
        }

        // Never position-seek live streams (each peer has its own live-edge timeline).
        guard party.isPlaying && localPlaying && !lastReportedIsLive else { return }
        // Player reports arrive about once a second; extrapolate to now at the room's rate.
        let sinceReport = Date().timeIntervalSince(lastReportedAt)
        guard sinceReport < 3 else { return }
        let localPos = reportedPos + max(0, sinceReport) * party.playbackRate
        let drift = expectedPositionSec() - localPos

        // Allow at most one corrective drift seek every 5s so a slow peer doesn't enter a seek-rebuffer loop.
        if abs(drift) > 1.8 && Date().timeIntervalSince(lastDriftSeekAt) >= 5.0 {
            lastDriftSeekAt = Date()
            _ = dispatchApplyPlayback(playing: true, positionSec: expectedPositionSec(), playbackRate: party.playbackRate)
        }
    }

    private func stopSubscriptions() {
        stateSub?.cancel(); stateSub = nil
        messagesSub?.cancel(); messagesSub = nil
        signalsSub?.cancel(); signalsSub = nil
        heartbeatTask?.cancel(); heartbeatTask = nil
        driftTask?.cancel(); driftTask = nil
        retryTask?.cancel(); retryTask = nil
        recentEpisodeEnd = nil
        cancelEpisodeAdvance()
    }

    private func scheduleResubscribe(code: String) {
        guard activeCode == code, party?.isActive != false, retryTask == nil else { return }
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self, self.activeCode == code else { return }
            self.retryTask = nil
            self.startSubscriptions(code: code)
        }
    }

    private func handleMembershipLost(code: String) {
        guard activeCode == code else { return }
        resetVoiceSignaling()
        voice.teardown()
        stopSubscriptions()
        // Clear stale room state before auto-rejoin so a failed retry exposes the Disconnected / Rejoin UI.
        party = nil
        members = []
        if !attemptedAutoRejoin {
            attemptedAutoRejoin = true
            isReconnecting = true
            Task {
                await joinParty(code: code)
                isReconnecting = false
                if party == nil {
                    disconnectedCode = code
                }
            }
        } else {
            disconnectedCode = code
            error = "Disconnected from Watch Party \(code). Tap Rejoin to reconnect."
        }
    }

    private func handleStateReply(_ reply: WatchPartyStateReply?, subscribedCode: String) {
        guard let reply else {
            handleMembershipLost(code: subscribedCode)
            return
        }

        // Multi-sample server clock offset (max of recent 5 samples avoids cached query underestimates).
        let currentGeneration = AccountSync.shared.client?.generation
        if clockSampleGeneration != currentGeneration {
            clockSampleGeneration = currentGeneration
            clockSamples.removeAll()
        }
        let sample = reply.serverNow - Date().timeIntervalSince1970 * 1000.0
        clockSamples.append(sample)
        if clockSamples.count > 5 { clockSamples.removeFirst(clockSamples.count - 5) }

        let mediaChanged = party?.id != reply.party.id || party?.mediaUrl != reply.party.mediaUrl
        let locallyAdvanced = mediaChanged && reply.party.updatedByPeerId == peerId &&
            party?.resolvedService == reply.party.resolvedService &&
            episodeAdvance.map { $0.syncing && $0.id == Self.watchEpisodeID(URL(string: reply.party.mediaUrl), service: reply.party.resolvedService) } == true
        if mediaChanged {
            previousPartyMediaURL = party.flatMap { $0.id == reply.party.id ? URL(string: $0.mediaUrl) : nil }
            recentEpisodeEnd = nil
            cancelEpisodeAdvance()
        }
        party = reply.party
        members = reply.members
        queue = reply.queue ?? []
        if mediaChanged {
            lastAdvancedQueueItemID = nil
            hadMatchingPartyPlayback = false
            lastIntentSerialBySource.removeAll()
        }
        disconnectedCode = nil
        if !reply.party.isActive {
            recentEpisodeEnd = nil
            cancelEpisodeAdvance()
        }

        // Ending a room immediately releases microphone capture and stops heartbeats.
        if !reply.party.isActive {
            resetVoiceSignaling()
            voice.teardown()
            heartbeatTask?.cancel(); heartbeatTask = nil
            driftTask?.cancel(); driftTask = nil
            return
        }

        if voice.isJoined && voicePresenceConfirmed {
            let voicePeers = reply.members.filter { $0.voiceJoined && $0.peerId != peerId }.map(\.peerId)
            voice.setPeers(voicePeers)
        }

        if reply.party.mediaUrl != lastOpenedMediaURL,
           let url = URL(string: reply.party.mediaUrl),
           url.scheme?.lowercased() == "https",
           let service = reply.party.resolvedService {
            lastOpenedMediaURL = reply.party.mediaUrl
            knownContentDuration = nil
            clearReportedPlayback()
            pendingApplyPartyVersion = locallyAdvanced ? nil : reply.party.stateVersion
            if !locallyAdvanced {
                pendingApplySince = Date()
                dispatchOpenMedia(url: url, service: service)
            }
        }

        // A local echo can arrive before its command reply. Leave local application to that reply.
        if reply.party.stateVersion > lastAppliedVersion, reply.party.updatedByPeerId != peerId {
            lastAppliedVersion = reply.party.stateVersion
            pendingApplyPartyVersion = reply.party.stateVersion
            pendingApplySince = Date()
            if !isAdPlaying && !isBuffering && matchesPartyMedia(lastReportedURL) && !isLikelyAd(url: lastReportedURL, duration: lastReportedDuration) {
                if dispatchApplyPlayback(playing: reply.party.isPlaying, positionSec: expectedPositionSec(), playbackRate: reply.party.playbackRate) {
                    pendingApplyPartyVersion = nil
                    suppressLocalBroadcastUntil = Date().addingTimeInterval(Self.playbackSuppressionDuration)
                    suppressedEchoPlaying = reply.party.isPlaying
                }
            }
        }
    }

    private func processIncomingSignals(code: String) {
        guard incomingSignalTask == nil, retrySignalsTask == nil, pendingIncomingSignals != nil,
              voice.isReady, voice.isJoined, voicePresenceConfirmed,
              let client = AccountSync.shared.client else { return }
        let token = voiceJoinToken
        incomingSignalTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.voiceJoinToken == token { self.incomingSignalTask = nil }
            }
            while !Task.isCancelled, self.voiceJoinToken == token, let signals = self.pendingIncomingSignals {
                self.pendingIncomingSignals = nil
                var ids: [String] = []
                var unhandled: [WatchPartySignal] = []
                var blockedPeers: Set<String> = []
                for signal in signals {
                    if !self.processedSignalSet.contains(signal.id) {
                        if blockedPeers.contains(signal.fromPeerId) {
                            unhandled.append(signal)
                            continue
                        }
                        let handled = await self.voice.handleIncomingSignal(id: signal.id, fromPeerId: signal.fromPeerId, kind: signal.kind, payload: signal.payload)
                        guard !Task.isCancelled, self.voiceJoinToken == token else { return }
                        if !handled {
                            let attempts = self.incomingSignalAttempts[signal.id, default: 0] + 1
                            if attempts < 3 {
                                self.incomingSignalAttempts[signal.id] = attempts
                                unhandled.append(signal)
                                blockedPeers.insert(signal.fromPeerId)
                                continue
                            }
                        }
                        self.incomingSignalAttempts.removeValue(forKey: signal.id)
                        self.processedSignalOrder.append(signal.id)
                        self.processedSignalSet.insert(signal.id)
                    }
                    ids.append(signal.id)
                }
                if !ids.isEmpty {
                    try? await client.callFastVoid("watchParty:ackSignals", args: [
                        "code": code,
                        "peerId": self.peerId,
                        "signalIds": ids,
                    ])
                    guard !Task.isCancelled, self.voiceJoinToken == token else { return }
                }
                let overflow = max(0, self.processedSignalOrder.count - 500)
                for old in self.processedSignalOrder.prefix(overflow) { self.processedSignalSet.remove(old) }
                self.processedSignalOrder.removeFirst(overflow)
                if !unhandled.isEmpty {
                    let unhandledIDs = Set(unhandled.map(\.id))
                    self.pendingIncomingSignals = unhandled +
                        (self.pendingIncomingSignals ?? []).filter { !unhandledIDs.contains($0.id) }
                    self.retrySignalsTask = Task { [weak self] in
                        try? await Task.sleep(for: .milliseconds(500))
                        guard !Task.isCancelled, let self else { return }
                        self.retrySignalsTask = nil
                        guard self.activeCode == code else { return }
                        self.processIncomingSignals(code: code)
                    }
                    return
                }
            }
        }
    }
}
