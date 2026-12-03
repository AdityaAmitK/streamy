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
    let hostSubject: String
    let hostPeerId: String
    let hostName: String
    let title: String
    let mediaUrl: String
    let service: String?
    let posterUrl: String?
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
    private(set) var messages: [WatchPartyMessage] = []
    private(set) var isBusy = false
    private(set) var isReconnecting = false
    private(set) var disconnectedCode: String?
    private(set) var error: String?
    /// Shows the Watch Party sheet/panel when opened by the user or a deep link.
    var isPresented = false
    /// Pending invite code captured from a `streamy://party/CODE` deep link.
    var pendingJoinCode: String?

    let voice = WatchPartyVoiceBridge()

    /// Fallback open-media hook (used by iOS RootView); macOS windows register per-window open + apply handlers.
    @ObservationIgnored var onOpenMedia: (@MainActor (_ url: URL, _ service: StreamingService?) -> Void)?
    @ObservationIgnored private var playbackHandlers: [String: (open: (@MainActor (_ url: URL, _ service: StreamingService?) -> Void)?, setRate: (@MainActor (_ playbackRate: Double) -> Bool)?, apply: @MainActor (_ playing: Bool, _ positionSec: Double, _ playbackRate: Double) -> Bool)] = [:]
    @ObservationIgnored private var handlerOrder: [String] = []
    @ObservationIgnored private var ownerHandlerID: String?
    @ObservationIgnored private var windowPlayingState: [String: Bool] = [:]

    func registerPlaybackHandler(
        id: String,
        open: (@MainActor (_ url: URL, _ service: StreamingService?) -> Void)? = nil,
        setRate: (@MainActor (_ playbackRate: Double) -> Bool)? = nil,
        apply: @escaping @MainActor (_ playing: Bool, _ positionSec: Double, _ playbackRate: Double) -> Bool
    ) {
        playbackHandlers[id] = (open: open, setRate: setRate, apply: apply)
        if !handlerOrder.contains(id) { handlerOrder.append(id) }
        if ownerHandlerID == nil { ownerHandlerID = id }
    }

    func unregisterPlaybackHandler(id: String) {
        playbackHandlers.removeValue(forKey: id)
        handlerOrder.removeAll { $0 == id }
        windowPlayingState.removeValue(forKey: id)
        if ownerHandlerID == id {
            ownerHandlerID = handlerOrder.last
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
            nudgedRate = nil
            return true
        }
        // Match dispatchOpenMedia order (newest registered handler first).
        for id in handlerOrder.reversed() where id != ownerHandlerID {
            if let entry = playbackHandlers[id], entry.apply(playing, positionSec, playbackRate) {
                ownerHandlerID = id
                nudgedRate = nil
                return true
            }
        }
        return false
    }

    /// Rate-only change on the owning player (never seeks). Falls back to `apply` with the player's own current
    /// position, which stays under the handler's seek threshold.
    private func dispatchSetRate(_ rate: Double, playing: Bool, currentPositionSec: Double) -> Bool {
        guard let ownerID = ownerHandlerID, let entry = playbackHandlers[ownerID] else { return false }
        if let setRate = entry.setRate { return setRate(rate) }
        return entry.apply(playing, currentPositionSec, rate)
    }

    private func clearReportedPlayback() {
        lastReportedURL = nil
        lastReportedPosition = nil
        lastReportedAt = .distantPast
        lastReportedPlaying = nil
        nudgedRate = nil
        lastReportedDuration = 0
        isAdPlaying = false
    }

    @ObservationIgnored private var activeCode: String?
    @ObservationIgnored private var stateSub: AnyCancellable?
    @ObservationIgnored private var messagesSub: AnyCancellable?
    @ObservationIgnored private var signalsSub: AnyCancellable?
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var driftTask: Task<Void, Never>?
    @ObservationIgnored private var retryTask: Task<Void, Never>?
    @ObservationIgnored private var clockSamples: [Double] = []
    /// When `lastReportedPosition` arrived, so the drift loop can extrapolate between ~1 s player reports.
    @ObservationIgnored private var lastReportedAt: Date = .distantPast
    /// Playback rate currently applied as a drift micro-nudge (`nil` = the party's exact rate).
    @ObservationIgnored private var nudgedRate: Double?
    @ObservationIgnored private var lastAppliedVersion: Double = -1
    @ObservationIgnored private var pendingApplyPartyVersion: Double?
    @ObservationIgnored private var pendingApplySince: Date = .distantPast
    @ObservationIgnored private var lastOpenedMediaURL: String?
    @ObservationIgnored private var suppressLocalBroadcastUntil: Date = .distantPast
    @ObservationIgnored private var lastReportedURL: URL?
    @ObservationIgnored private var lastReportedPosition: Double?
    @ObservationIgnored private var lastReportedPlaying: Bool?
    @ObservationIgnored private var lastReportedDuration: Double = 0
    @ObservationIgnored private var knownContentDuration: Double?
    @ObservationIgnored private var isAdPlaying = false
    @ObservationIgnored private var processedSignalOrder: [String] = []
    @ObservationIgnored private var processedSignalSet: Set<String> = []
    @ObservationIgnored private var attemptedAutoRejoin = false
    @ObservationIgnored private var voiceJoinToken = UUID()
    @ObservationIgnored private var voicePresenceConfirmed = false
    @ObservationIgnored private var pendingOutboundSignals: [(toPeerId: String, kind: String, payload: String)] = []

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
            Task { await self.sendSignal(code: code, toPeerId: toPeerId, kind: kind, payload: payload) }
        }
        voice.onJoinedChanged = { [weak self] joined in
            guard let self else { return }
            if !joined {
                self.voicePresenceConfirmed = false
                self.pendingOutboundSignals.removeAll()
                if let code = self.party?.code, self.party?.isActive == true {
                    Task { _ = await self.publishVoicePresence(code: code, joined: false, muted: false) }
                }
                return
            }
            guard self.voice.isJoined, self.voice.wantsVoice, let code = self.party?.code, self.party?.isActive == true else {
                self.voice.leave()
                return
            }
            let token = self.voiceJoinToken
            Task { [weak self] in
                guard let self else { return }
                let ok = await self.publishVoicePresence(code: code, joined: true, muted: self.voice.isMuted)
                // If superseded by a leave or newer join attempt, return without touching the shared bridge or presence.
                guard token == self.voiceJoinToken else { return }
                guard self.party?.code == code, self.party?.isActive == true else {
                    self.voice.leave()
                    if ok { _ = await self.publishVoicePresence(code: code, joined: false, muted: false) }
                    return
                }
                if !ok {
                    self.voice.leave()
                    self.error = "Couldn't join voice right now. Try again."
                    return
                }
                // Drain the live queue completely so signals arriving mid-flush are never stranded.
                while !self.pendingOutboundSignals.isEmpty {
                    guard token == self.voiceJoinToken, self.party?.code == code, self.party?.isActive == true else { return }
                    let sig = self.pendingOutboundSignals.removeFirst()
                    await self.sendSignal(code: code, toPeerId: sig.toPeerId, kind: sig.kind, payload: sig.payload)
                }
                guard token == self.voiceJoinToken, self.party?.code == code, self.party?.isActive == true else { return }
                self.voicePresenceConfirmed = true
                let voicePeers = self.members.filter { $0.voiceJoined && $0.peerId != self.peerId }.map(\.peerId)
                self.voice.activatePeers(voicePeers)
            }
        }
    }

    var isInParty: Bool { party != nil }

    var myMember: WatchPartyMember? { members.first { $0.peerId == peerId } }

    /// Host authority is per-device (`role == "host"`), matching backend authorization.
    var isHost: Bool {
        myMember?.isHost == true
    }

    var canControlPlayback: Bool {
        guard let party, party.isActive else { return false }
        return isHost || party.allowParticipantControl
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
        if let client = AccountSync.shared.client, client.hasClockSync { return client.clockOffsetMs }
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

    // MARK: - Media matching

    func matchesPartyMedia(_ url: URL?) -> Bool {
        guard let party, let url, let partyURL = URL(string: party.mediaUrl) else { return false }
        if let ytA = Self.youtubeVideoID(from: url), let ytB = Self.youtubeVideoID(from: partyURL) {
            return ytA == ytB
        }
        if let nfA = Self.netflixTitleID(from: url), let nfB = Self.netflixTitleID(from: partyURL) {
            return nfA == nfB
        }
        let hostA = (url.host ?? "").lowercased().replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        let hostB = (partyURL.host ?? "").lowercased().replacingOccurrences(of: "^www\\.", with: "", options: .regularExpression)
        guard !hostA.isEmpty, hostA == hostB else { return false }
        let pathA = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        let pathB = partyURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        return pathA == pathB
    }

    private static func netflixTitleID(from url: URL) -> String? {
        let host = (url.host ?? "").lowercased()
        guard host == "netflix.com" || host.hasSuffix(".netflix.com") else { return nil }
        let parts = url.pathComponents
        for kind in ["watch", "title"] {
            if let idx = parts.firstIndex(of: kind), idx + 1 < parts.count {
                let candidate = parts[idx + 1]
                if !candidate.isEmpty && candidate.allSatisfy(\.isNumber) { return candidate }
            }
        }
        return nil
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
        voiceJoinToken = UUID()
        voicePresenceConfirmed = false
        pendingOutboundSignals.removeAll()
        stopSubscriptions()
        voice.teardown()
        activeCode = nil
        party = nil
        members = []
        messages = []
        disconnectedCode = nil
        isReconnecting = false
        attemptedAutoRejoin = false
        suppressLocalBroadcastUntil = .distantPast
        lastAppliedVersion = -1
        pendingApplyPartyVersion = nil
        lastOpenedMediaURL = nil
        knownContentDuration = nil
        clearReportedPlayback()
        clockSamples.removeAll()
        processedSignalOrder.removeAll()
        processedSignalSet.removeAll()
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

    // MARK: - Party lifecycle

    func createParty(
        title: String,
        mediaUrl: String,
        service: StreamingService? = nil,
        posterUrl: String? = nil,
        positionSec: Double = 0,
        isPlaying: Bool = false,
        allowParticipantControl: Bool = false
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

        var args: [String: Any] = [
            "peerId": peerId,
            "displayName": displayName,
            "platform": platformName,
            "title": title.isEmpty ? "Watch Party" : title,
            "mediaUrl": mediaUrl,
            "positionSec": max(0, positionSec),
            "isPlaying": isPlaying,
            "allowParticipantControl": allowParticipantControl,
        ]
        if let service { args["service"] = service.rawValue }
        if let posterUrl, !posterUrl.isEmpty { args["posterUrl"] = posterUrl }

        do {
            let reply: WatchPartyJoinReply = try await client.call("watchParty:create", args: args)
            activeCode = reply.code
            attemptedAutoRejoin = false
            lastOpenedMediaURL = mediaUrl
            lastAppliedVersion = -1
            pendingApplyPartyVersion = nil
            startSubscriptions(code: reply.code)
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
            startSubscriptions(code: reply.code)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func leaveParty() async {
        let currentCode = activeCode ?? party?.code
        voiceJoinToken = UUID()
        voicePresenceConfirmed = false
        pendingOutboundSignals.removeAll()
        stopSubscriptions()
        voice.teardown()
        activeCode = nil
        party = nil
        members = []
        messages = []
        disconnectedCode = nil
        isReconnecting = false
        lastAppliedVersion = -1
        pendingApplyPartyVersion = nil
        lastOpenedMediaURL = nil
        knownContentDuration = nil
        attemptedAutoRejoin = false
        suppressLocalBroadcastUntil = .distantPast
        clearReportedPlayback()
        clockSamples.removeAll()
        processedSignalOrder.removeAll()
        processedSignalSet.removeAll()
        error = nil

        if let currentCode, let client = AccountSync.shared.client {
            try? await client.callVoid("watchParty:leave", args: ["code": currentCode, "peerId": peerId])
        }
    }

    func endParty() async {
        guard let code = party?.code, isHost, let client = AccountSync.shared.client else { return }
        do {
            try await client.callVoid("watchParty:end", args: ["code": code, "peerId": peerId])
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: - Playback sync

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
    ) async {
        guard let code = party?.code, canControlPlayback, let client = AccountSync.shared.client else { return }
        let clampedRate = min(4.0, max(0.25, playbackRate))
        var args: [String: Any] = [
            "code": code,
            "peerId": peerId,
            "isPlaying": isPlaying,
            "positionSec": max(0, positionSec),
            "playbackRate": clampedRate,
        ]
        if let title { args["title"] = title }
        if let mediaUrl { args["mediaUrl"] = mediaUrl }
        if let service { args["service"] = service.rawValue }
        if let posterUrl { args["posterUrl"] = posterUrl }
        if let baseVersion { args["baseVersion"] = baseVersion }
        args["clientUpdatedAt"] = Int64((Date().timeIntervalSince1970 * 1000.0 + clockOffsetMs).rounded())

        suppressLocalBroadcastUntil = Date().addingTimeInterval(3.5)
        do {
            let reply: WatchPartySyncReply = try await client.callFast("watchParty:syncPlayback", args: args)
            if reply.applied != false {
                lastAppliedVersion = max(lastAppliedVersion, reply.stateVersion)
                if applyLocally {
                    if isAdPlaying || !matchesPartyMedia(lastReportedURL) || !dispatchApplyPlayback(playing: isPlaying, positionSec: max(0, positionSec), playbackRate: clampedRate) {
                        pendingApplyPartyVersion = reply.stateVersion
                        pendingApplySince = Date()
                    }
                }
            } else if applyLocally {
                self.error = "Playback was updated by someone else. Try again."
            }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func updateAllowParticipantControl(_ allowed: Bool) async {
        guard let code = party?.code, isHost, let client = AccountSync.shared.client else { return }
        do {
            try await client.callVoid("watchParty:updateSettings", args: [
                "code": code,
                "peerId": peerId,
                "allowParticipantControl": allowed,
            ])
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Clears playback telemetry when the owning window navigates away or closes its video player.
    func reportLocalPlaybackEnded(sourceID: String? = nil) {
        if let sourceID { windowPlayingState.removeValue(forKey: sourceID) }
        if let sourceID, let ownerID = ownerHandlerID, ownerID != sourceID { return }
        clearReportedPlayback()
    }

    /// Called by Mac/iOS video controllers as playback progresses; updates telemetry and pushes user-driven state changes.
    func reportLocalPlayback(url: URL?, playing: Bool, position: Double, duration: Double = 0, isAd: Bool = false, sourceID: String? = nil) {
        guard let party, party.isActive else { return }

        let urlMatches = matchesPartyMedia(url)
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
                    ownerHandlerID = sourceID
                }
            } else if !urlMatches {
                windowPlayingState.removeValue(forKey: sourceID)
            }
            if let ownerID = ownerHandlerID, ownerID != sourceID {
                return
            }
        }

        guard urlMatches else {
            clearReportedPlayback()
            return
        }

        if !isAd && duration > 45 {
            knownContentDuration = max(knownContentDuration ?? 0, duration)
        }
        // Keep isAdPlaying latched until non-ad content reports (so even a paused ad stays protected).
        if reportIsAd {
            isAdPlaying = true
            return
        }
        isAdPlaying = false

        lastReportedURL = url
        lastReportedPosition = position
        lastReportedAt = Date()
        lastReportedPlaying = playing
        lastReportedDuration = duration

        // If a remote update arrived before the player finished loading, apply it now that video is ready.
        if let pendingVersion = pendingApplyPartyVersion, pendingVersion == party.stateVersion {
            if dispatchApplyPlayback(playing: party.isPlaying, positionSec: expectedPositionSec(), playbackRate: party.playbackRate) {
                pendingApplyPartyVersion = nil
                suppressLocalBroadcastUntil = Date().addingTimeInterval(3.5)
                return
            }
            // While waiting for the player to become seekable (< 10s), suppress controller broadcasts so pre-load position≈0 never resets the party.
            if Date().timeIntervalSince(pendingApplySince) < 10.0 {
                return
            }
            pendingApplyPartyVersion = nil
        }

        guard canControlPlayback else {
            // Non-controlling participants automatically reconcile back to the party's play/pause & position.
            if Date() >= suppressLocalBroadcastUntil {
                let expected = expectedPositionSec()
                if playing != party.isPlaying || (party.isPlaying && abs(position - expected) > 2.0) {
                    if dispatchApplyPlayback(playing: party.isPlaying, positionSec: expected, playbackRate: party.playbackRate) {
                        suppressLocalBroadcastUntil = Date().addingTimeInterval(3.5)
                    }
                }
            }
            return
        }
        guard Date() >= suppressLocalBroadcastUntil else { return }

        let expected = expectedPositionSec()
        let playChanged = (playing != party.isPlaying)
        let seekJumped = abs(position - expected) > 3.0
        if playChanged || seekJumped {
            Task {
                await syncPlayback(
                    isPlaying: playing,
                    positionSec: position,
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

    func sendMessage(_ body: String, kind: String = "chat") async {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let code = party?.code, party?.isActive == true, let client = AccountSync.shared.client else { return }
        do {
            try await client.callVoid("watchParty:sendMessage", args: [
                "code": code,
                "peerId": peerId,
                "body": String(trimmed.prefix(500)),
                "kind": kind,
            ])
        } catch {
            self.error = error.localizedDescription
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
        let voicePeers = members.filter { $0.voiceJoined && $0.peerId != peerId }.map(\.peerId)
        // Presence is published ONLY after the bridge reports joined (via voice.onJoinedChanged); peers activate after confirmation.
        voice.join(peerId: peerId, peers: voicePeers, iceServers: iceServers)
    }

    func leaveVoice() async {
        voiceJoinToken = UUID()
        voicePresenceConfirmed = false
        pendingOutboundSignals.removeAll()
        voice.leave()
        guard let code = party?.code else { return }
        _ = await publishVoicePresence(code: code, joined: false, muted: false)
    }

    func toggleMute() async {
        let next = !voice.isMuted
        voice.setMuted(next)
        guard let code = party?.code, voice.isJoined else { return }
        _ = await publishVoicePresence(code: code, joined: true, muted: next)
    }

    func toggleDeafen() {
        voice.setDeafened(!voice.isDeafened)
    }

    @discardableResult
    private func publishVoicePresence(code: String, joined: Bool, muted: Bool) async -> Bool {
        guard let client = AccountSync.shared.client else { return false }
        do {
            try await client.callVoid("watchParty:setVoiceState", args: [
                "code": code,
                "peerId": peerId,
                "voiceJoined": joined,
                "voiceMuted": muted,
            ])
            return true
        } catch {
            return false
        }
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

    private func sendSignal(code: String, toPeerId: String, kind: String, payload: String) async {
        guard let client = AccountSync.shared.client else { return }
        try? await client.callVoid("watchParty:sendSignal", args: [
            "code": code,
            "fromPeerId": peerId,
            "toPeerId": toPeerId,
            "kind": kind,
            "payload": payload,
        ])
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
            self?.handleIncomingSignals(signals, code: code)
        }, onError: { [weak self] _ in
            self?.scheduleResubscribe(code: code)
        })

        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled, let self, let activeCode = self.party?.code, self.party?.isActive == true,
                      let client = AccountSync.shared.client else { continue }
                var args: [String: Any] = ["code": activeCode, "peerId": self.peerId]
                if !self.isAdPlaying {
                    if let pos = self.lastReportedPosition, self.matchesPartyMedia(self.lastReportedURL) {
                        args["reportedPositionSec"] = pos
                    }
                    if let playing = self.lastReportedPlaying, self.matchesPartyMedia(self.lastReportedURL) {
                        args["reportedPlaying"] = playing
                    }
                }
                // Transient network/auth errors are ignored here; actual membership loss is caught by the reactive `state` nil reply.
                try? await client.callVoid("watchParty:heartbeat", args: args)
            }
        }

        // Drift reconciliation every 300 ms while matching media is loaded: small drift is absorbed with a
        // playbackRate micro-nudge (no seek, no rebuffer); large drift hard-seeks. Also reverts a local pause for
        // non-controllers.
        driftTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, let self else { continue }
                self.reconcileDrift()
            }
        }
    }

    private func reconcileDrift() {
        guard let party, party.isActive else { return }
        guard !isAdPlaying,
              matchesPartyMedia(lastReportedURL),
              !isLikelyAd(url: lastReportedURL, duration: lastReportedDuration),
              let reportedPos = lastReportedPosition,
              let localPlaying = lastReportedPlaying,
              Date() >= suppressLocalBroadcastUntil else {
            // Ads and media changes must never run at a nudged speed.
            if isAdPlaying { restoreNudgedRate(party: party) }
            return
        }
        if !canControlPlayback && localPlaying != party.isPlaying {
            if dispatchApplyPlayback(playing: party.isPlaying, positionSec: expectedPositionSec(), playbackRate: party.playbackRate) {
                suppressLocalBroadcastUntil = Date().addingTimeInterval(3.5)
            }
            return
        }
        guard party.isPlaying && localPlaying else {
            restoreNudgedRate(party: party)
            return
        }
        // Player reports arrive about once a second; extrapolate to now at the rate actually playing.
        let sinceReport = Date().timeIntervalSince(lastReportedAt)
        guard sinceReport < 3 else { return }
        let localRate = nudgedRate ?? party.playbackRate
        let localPos = reportedPos + max(0, sinceReport) * localRate
        let drift = expectedPositionSec() - localPos

        if abs(drift) > 1.5 {
            if dispatchApplyPlayback(playing: true, positionSec: expectedPositionSec(), playbackRate: party.playbackRate) {
                suppressLocalBroadcastUntil = Date().addingTimeInterval(3.5)
            }
        } else if abs(drift) > 0.08 {
            var delta = max(-0.08, min(0.08, drift * 0.25))
            if abs(delta) < 0.03 { delta = delta < 0 ? -0.03 : 0.03 }
            let rate = party.playbackRate * (1 + delta)
            if let current = nudgedRate, abs(current - rate) < 0.005 { return }
            if dispatchSetRate(rate, playing: true, currentPositionSec: localPos) { nudgedRate = rate }
        } else if abs(drift) <= 0.04 {
            restoreNudgedRate(party: party, currentPositionSec: localPos)
        }
    }

    private func restoreNudgedRate(party: WatchPartyRoom, currentPositionSec: Double? = nil) {
        guard nudgedRate != nil else { return }
        let position = currentPositionSec ?? lastReportedPosition ?? 0
        if dispatchSetRate(party.playbackRate, playing: lastReportedPlaying ?? party.isPlaying, currentPositionSec: position) || ownerHandlerID == nil {
            nudgedRate = nil
        }
    }

    private func stopSubscriptions() {
        stateSub?.cancel(); stateSub = nil
        messagesSub?.cancel(); messagesSub = nil
        signalsSub?.cancel(); signalsSub = nil
        heartbeatTask?.cancel(); heartbeatTask = nil
        driftTask?.cancel(); driftTask = nil
        retryTask?.cancel(); retryTask = nil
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
        let sample = reply.serverNow - Date().timeIntervalSince1970 * 1000.0
        clockSamples.append(sample)
        if clockSamples.count > 5 { clockSamples.removeFirst(clockSamples.count - 5) }

        party = reply.party
        members = reply.members
        disconnectedCode = nil

        // Ending a room immediately releases microphone capture and stops heartbeats.
        if !reply.party.isActive {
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
            pendingApplyPartyVersion = reply.party.stateVersion
            pendingApplySince = Date()
            dispatchOpenMedia(url: url, service: service)
        }

        if reply.party.stateVersion != lastAppliedVersion {
            lastAppliedVersion = reply.party.stateVersion
            // Suppress echo by originating peer (device), not account, and only clear pending if a live handler actually applied it.
            if reply.party.updatedByPeerId != peerId {
                pendingApplyPartyVersion = reply.party.stateVersion
                pendingApplySince = Date()
                if !isAdPlaying && matchesPartyMedia(lastReportedURL) && !isLikelyAd(url: lastReportedURL, duration: lastReportedDuration) {
                    if dispatchApplyPlayback(playing: reply.party.isPlaying, positionSec: expectedPositionSec(), playbackRate: reply.party.playbackRate) {
                        pendingApplyPartyVersion = nil
                        suppressLocalBroadcastUntil = Date().addingTimeInterval(3.5)
                    }
                }
            }
        }
    }

    private func handleIncomingSignals(_ signals: [WatchPartySignal], code: String) {
        // Never acknowledge and drop signals while not participating in voice.
        guard voice.isJoined || voice.isJoining else { return }
        var fresh: [WatchPartySignal] = []
        for sig in signals {
            if processedSignalSet.insert(sig.id).inserted {
                processedSignalOrder.append(sig.id)
                fresh.append(sig)
            }
        }
        if processedSignalOrder.count > 500 {
            let overflow = processedSignalOrder.count - 500
            for old in processedSignalOrder.prefix(overflow) { processedSignalSet.remove(old) }
            processedSignalOrder.removeFirst(overflow)
        }
        guard !fresh.isEmpty else { return }
        for sig in fresh {
            voice.handleIncomingSignal(id: sig.id, fromPeerId: sig.fromPeerId, kind: sig.kind, payload: sig.payload)
        }
        let ids: [Any] = fresh.map { $0.id }
        Task {
            try? await AccountSync.shared.client?.callVoid("watchParty:ackSignals", args: [
                "code": code,
                "peerId": peerId,
                "signalIds": ids,
            ])
        }
    }
}
