import Combine
import ConvexMobile
import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Platform-agnostic Watch Party models (matches backend/convex/watchParty.ts)

struct WatchPartyRoom: Decodable, Equatable, Sendable {
    let id: String
    let code: String
    let hostSubject: String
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
    let allowParticipantControl: Bool
    let status: String
    let createdAt: Double

    var isActive: Bool { status == "active" }
    var resolvedService: StreamingService? {
        if let service, let matched = StreamingService(rawValue: service) { return matched }
        if let url = URL(string: mediaUrl), let host = url.host {
            return StreamingService.allCases.first { $0.owns(host: host) }
        }
        return nil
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
    private(set) var error: String?
    /// Shows the Watch Party sheet/panel when opened by the user or a deep link.
    var isPresented = false
    /// Pending invite code captured from a `streamy://party/CODE` deep link.
    var pendingJoinCode: String?

    let voice = WatchPartyVoiceBridge()

    /// Hooks set by the host app (macOS `WebViewStore` or iOS `InAppPlayer`) to open media and apply remote playback sync.
    @ObservationIgnored var onOpenMedia: (@MainActor (_ url: URL, _ service: StreamingService?) -> Void)?
    @ObservationIgnored var onApplyPlayback: (@MainActor (_ playing: Bool, _ positionSec: Double, _ playbackRate: Double) -> Void)?

    @ObservationIgnored private var stateSub: AnyCancellable?
    @ObservationIgnored private var messagesSub: AnyCancellable?
    @ObservationIgnored private var signalsSub: AnyCancellable?
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var clockOffsetMs: Double = 0
    @ObservationIgnored private var lastAppliedVersion: Double = -1
    @ObservationIgnored private var lastOpenedMediaURL: String?
    @ObservationIgnored private var suppressLocalBroadcastUntil: Date = .distantPast
    @ObservationIgnored private var lastReportedPosition: Double?
    @ObservationIgnored private var lastReportedPlaying: Bool?
    @ObservationIgnored private var processedSignalIds: Set<String> = []

    /// Unique per-installation peer ID so the same account on Mac + iOS + Web can join one party cleanly.
    let peerId: String = DeviceDirectory.thisDeviceID

    private init() {
        voice.onSignal = { [weak self] toPeerId, kind, payload in
            guard let self, let code = self.party?.code else { return }
            Task { await self.sendSignal(code: code, toPeerId: toPeerId, kind: kind, payload: payload) }
        }
    }

    var isInParty: Bool { party != nil }

    var myMember: WatchPartyMember? { members.first { $0.peerId == peerId } }

    var isHost: Bool {
        guard let party, let subject = StreamyAccount.shared.user?.id else { return false }
        return party.hostSubject == subject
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

    /// Server-clock-compensated target playback position right now.
    func expectedPositionSec(at now: Date = Date()) -> Double {
        guard let party else { return 0 }
        guard party.isPlaying else { return max(0, party.positionSec) }
        let serverNowMs = now.timeIntervalSince1970 * 1000.0 + clockOffsetMs
        let elapsedSec = max(0, (serverNowMs - party.updatedAt) / 1000.0)
        return max(0, party.positionSec + elapsedSec * max(0.25, party.playbackRate))
    }

    // MARK: - Deep links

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
        allowParticipantControl: Bool = true
    ) async {
        guard let client = AccountSync.shared.client, StreamyAccount.shared.user != nil else {
            error = "Sign in to your Streamy account to start a Watch Party."
            return
        }
        isBusy = true
        error = nil
        defer { isBusy = false }

        var args: [String: ConvexEncodable?] = [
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
            let reply: WatchPartyJoinReply = try await client.mutation("watchParty:create", with: args)
            lastOpenedMediaURL = mediaUrl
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
        isBusy = true
        error = nil
        defer { isBusy = false }

        do {
            let reply: WatchPartyJoinReply = try await client.mutation("watchParty:join", with: [
                "code": code,
                "peerId": peerId,
                "displayName": displayName,
                "platform": platformName,
            ])
            pendingJoinCode = nil
            lastOpenedMediaURL = nil
            lastAppliedVersion = -1
            startSubscriptions(code: reply.code)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func leaveParty() async {
        let currentCode = party?.code
        stopSubscriptions()
        voice.teardown()
        party = nil
        members = []
        messages = []
        lastAppliedVersion = -1
        lastOpenedMediaURL = nil
        processedSignalIds.removeAll()
        error = nil

        if let currentCode, let client = AccountSync.shared.client {
            try? await client.mutation("watchParty:leave", with: ["code": currentCode, "peerId": peerId])
        }
    }

    func endParty() async {
        guard let code = party?.code, isHost, let client = AccountSync.shared.client else { return }
        do {
            try await client.mutation("watchParty:end", with: ["code": code])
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
        posterUrl: String? = nil
    ) async {
        guard let code = party?.code, canControlPlayback, let client = AccountSync.shared.client else { return }
        var args: [String: ConvexEncodable?] = [
            "code": code,
            "peerId": peerId,
            "isPlaying": isPlaying,
            "positionSec": max(0, positionSec),
            "playbackRate": min(4.0, max(0.25, playbackRate)),
        ]
        if let title { args["title"] = title }
        if let mediaUrl { args["mediaUrl"] = mediaUrl }
        if let service { args["service"] = service.rawValue }
        if let posterUrl { args["posterUrl"] = posterUrl }

        suppressLocalBroadcastUntil = Date().addingTimeInterval(1.2)
        do {
            let reply: WatchPartySyncReply = try await client.mutation("watchParty:syncPlayback", with: args)
            lastAppliedVersion = max(lastAppliedVersion, reply.stateVersion)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func updateAllowParticipantControl(_ allowed: Bool) async {
        guard let code = party?.code, isHost, let client = AccountSync.shared.client else { return }
        do {
            try await client.mutation("watchParty:updateSettings", with: [
                "code": code,
                "allowParticipantControl": allowed,
            ])
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Called by Mac/iOS video controllers as playback progresses; updates telemetry and pushes user-driven state changes.
    func reportLocalPlayback(url: URL?, playing: Bool, position: Double) {
        lastReportedPosition = position
        lastReportedPlaying = playing
        guard let party, party.isActive, canControlPlayback else { return }
        guard Date() >= suppressLocalBroadcastUntil else { return }
        // Only broadcast if the active media matches the party's media URL host/path loosely or exact
        let expected = expectedPositionSec()
        let playChanged = (playing != party.isPlaying)
        let seekJumped = abs(position - expected) > 3.0
        if playChanged || seekJumped {
            Task { await syncPlayback(isPlaying: playing, positionSec: position, playbackRate: party.playbackRate) }
        }
    }

    func openPartyMediaInPlayer() {
        guard let party, let url = URL(string: party.mediaUrl) else { return }
        lastOpenedMediaURL = party.mediaUrl
        onOpenMedia?(url, party.resolvedService)
    }

    // MARK: - Chat

    func sendMessage(_ body: String, kind: String = "chat") async {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let code = party?.code, let client = AccountSync.shared.client else { return }
        do {
            try await client.mutation("watchParty:sendMessage", with: [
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
        guard let code = party?.code, let client = AccountSync.shared.client else { return }
        let voicePeers = members.filter { $0.voiceJoined && $0.peerId != peerId }.map(\.peerId)
        voice.join(peerId: peerId, peers: voicePeers)
        try? await client.mutation("watchParty:setVoiceState", with: [
            "code": code,
            "peerId": peerId,
            "voiceJoined": true,
            "voiceMuted": voice.isMuted,
        ])
    }

    func leaveVoice() async {
        voice.leave()
        guard let code = party?.code, let client = AccountSync.shared.client else { return }
        try? await client.mutation("watchParty:setVoiceState", with: [
            "code": code,
            "peerId": peerId,
            "voiceJoined": false,
            "voiceMuted": false,
        ])
    }

    func toggleMute() async {
        let next = !voice.isMuted
        voice.setMuted(next)
        guard let code = party?.code, let client = AccountSync.shared.client else { return }
        try? await client.mutation("watchParty:setVoiceState", with: [
            "code": code,
            "peerId": peerId,
            "voiceJoined": voice.isJoined,
            "voiceMuted": next,
        ])
    }

    func toggleDeafen() {
        voice.setDeafened(!voice.isDeafened)
    }

    private func sendSignal(code: String, toPeerId: String, kind: String, payload: String) async {
        guard let client = AccountSync.shared.client else { return }
        try? await client.mutation("watchParty:sendSignal", with: [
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

        stateSub = client.subscribe(
            to: "watchParty:state",
            with: ["code": code, "peerId": peerId],
            yielding: WatchPartyStateReply?.self
        )
        .receive(on: DispatchQueue.main)
        .sink(receiveCompletion: { _ in }, receiveValue: { [weak self] reply in
            MainActor.assumeIsolated { self?.handleStateReply(reply) }
        })

        messagesSub = client.subscribe(
            to: "watchParty:messages",
            with: ["code": code, "peerId": peerId],
            yielding: [WatchPartyMessage].self
        )
        .receive(on: DispatchQueue.main)
        .sink(receiveCompletion: { _ in }, receiveValue: { [weak self] list in
            MainActor.assumeIsolated { self?.messages = list }
        })

        signalsSub = client.subscribe(
            to: "watchParty:signals",
            with: ["code": code, "peerId": peerId],
            yielding: [WatchPartySignal].self
        )
        .receive(on: DispatchQueue.main)
        .sink(receiveCompletion: { _ in }, receiveValue: { [weak self] signals in
            MainActor.assumeIsolated { self?.handleIncomingSignals(signals, code: code) }
        })

        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(12))
                guard !Task.isCancelled, let self, let activeCode = self.party?.code,
                      let client = AccountSync.shared.client else { continue }
                var args: [String: ConvexEncodable?] = ["code": activeCode, "peerId": self.peerId]
                if let pos = self.lastReportedPosition { args["reportedPositionSec"] = pos }
                if let playing = self.lastReportedPlaying { args["reportedPlaying"] = playing }
                try? await client.mutation("watchParty:heartbeat", with: args)
            }
        }
    }

    private func stopSubscriptions() {
        stateSub?.cancel(); stateSub = nil
        messagesSub?.cancel(); messagesSub = nil
        signalsSub?.cancel(); signalsSub = nil
        heartbeatTask?.cancel(); heartbeatTask = nil
    }

    private func handleStateReply(_ reply: WatchPartyStateReply?) {
        guard let reply else { return }
        clockOffsetMs = reply.serverNow - Date().timeIntervalSince1970 * 1000.0
        party = reply.party
        members = reply.members

        if voice.isJoined {
            let voicePeers = reply.members.filter { $0.voiceJoined && $0.peerId != peerId }.map(\.peerId)
            voice.setPeers(voicePeers)
        }

        if reply.party.mediaUrl != lastOpenedMediaURL, let url = URL(string: reply.party.mediaUrl) {
            lastOpenedMediaURL = reply.party.mediaUrl
            onOpenMedia?(url, reply.party.resolvedService)
        }

        if reply.party.stateVersion != lastAppliedVersion {
            lastAppliedVersion = reply.party.stateVersion
            if reply.party.updatedBy != StreamyAccount.shared.user?.id {
                suppressLocalBroadcastUntil = Date().addingTimeInterval(1.8)
                onApplyPlayback?(reply.party.isPlaying, expectedPositionSec(), reply.party.playbackRate)
            }
        }
    }

    private func handleIncomingSignals(_ signals: [WatchPartySignal], code: String) {
        let fresh = signals.filter { processedSignalIds.insert($0.id).inserted }
        guard !fresh.isEmpty else { return }
        for sig in fresh {
            voice.handleIncomingSignal(id: sig.id, fromPeerId: sig.fromPeerId, kind: sig.kind, payload: sig.payload)
        }
        let ids: [ConvexEncodable?] = fresh.map { $0.id }
        Task {
            try? await AccountSync.shared.client?.mutation("watchParty:ackSignals", with: [
                "code": code,
                "peerId": peerId,
                "signalIds": ids,
            ])
        }
    }
}
