import Combine
import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif

/// Live playback state reported by a device (typically macOS) so another signed-in device (iOS) can control it.
struct RemotePlaybackState: Codable, Identifiable, Equatable, Sendable {
    let deviceId: String
    let deviceName: String
    let platform: String
    let service: String
    let serviceName: String
    let title: String
    let url: String?
    let artwork: String?
    var hasVideo: Bool
    var playing: Bool
    var position: Double
    var duration: Double
    var isLive: Bool
    var volume: Double
    var muted: Bool
    var playbackRate: Double
    var inFullscreen: Bool
    var hasCaptions: Bool
    var captionsEnabled: Bool
    var updatedAt: Double

    var id: String { deviceId }

    var artworkURL: URL? {
        guard let artwork, let url = URL(string: artwork), url.scheme == "https" else { return nil }
        return url
    }

    var pageURL: URL? {
        guard let url else { return nil }
        return URL(string: url)
    }

    var symbol: String {
        switch platform {
        case "macos": "laptopcomputer"
        case "ipados": "ipad"
        case "ios": "iphone"
        case "android": "smartphone"
        default: "display"
        }
    }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return serviceName.isEmpty ? "Playing on \(deviceName)" : serviceName
    }

    var hasTimeline: Bool { !isLive && duration > 0 }

    /// Estimates the live playback head between periodic reports while playing.
    func estimatedPosition(at now: Date = Date()) -> Double {
        guard playing, !isLive else { return position }
        let elapsed = max(0, now.timeIntervalSince1970 - updatedAt / 1000.0)
        let rate = playbackRate > 0 ? playbackRate : 1.0
        let estimated = position + elapsed * rate
        return duration > 0 ? min(duration, estimated) : estimated
    }
}

struct RemotePlaybackCommand: Decodable, Identifiable, Sendable {
    let id: String
    let action: String
    let value: Double
    let fromDeviceId: String?
    let createdAt: Double
}

/// Bridges remote playback state and commands between signed-in devices over Streamy's realtime WebSocket backend.
@MainActor @Observable
final class RemotePlaybackController {
    static let shared = RemotePlaybackController()

    /// Other signed-in devices currently reporting playback state.
    private(set) var states: [RemotePlaybackState] = []
    /// Explicit target device chosen in the remote UI.
    var selectedDeviceID: String? {
        didSet { onStatesChanged?(activeState) }
    }
    /// Last command error (transient, cleared on next successful command).
    private(set) var lastError: String?

    /// Invoked on the host (macOS) when a remote device sends a playback command.
    @ObservationIgnored var onCommand: ((String, Double) -> Void)?
    /// Invoked on the controller (iOS) whenever the active remote playback state changes.
    @ObservationIgnored var onStatesChanged: ((RemotePlaybackState?) -> Void)?

    @ObservationIgnored private var statesSubscription: AnyCancellable?
    @ObservationIgnored private var commandsSubscription: AnyCancellable?
    @ObservationIgnored private var handledCommandIDs: Set<String> = []
    @ObservationIgnored private var lastPublishedState: RemotePlaybackState?
    @ObservationIgnored private var lastPublishAt: Date = .distantPast
    @ObservationIgnored private var heartbeatTask: Task<Void, Never>?
    @ObservationIgnored private var watchingStates = false
    @ObservationIgnored private var listeningCommands = false

    private init() {
        AccountSync.shared.whenConnected { [weak self] in
            guard let self else { return }
            if self.watchingStates { self.subscribeStates() }
            if self.listeningCommands { self.subscribeCommands() }
            if let last = self.lastPublishedState, last.hasVideo {
                Task { await self.sendHostState(last) }
            }
        }
    }

    /// Best remote device state to show in the controller UI.
    var activeState: RemotePlaybackState? {
        if let selectedDeviceID, let match = states.first(where: { $0.deviceId == selectedDeviceID }) {
            return match
        }
        return states.first(where: { $0.playing && $0.hasVideo })
            ?? states.first(where: { $0.hasVideo })
            ?? states.first
    }

    /// All controllable desktop devices on the account (including Macs not currently reporting a video).
    var macDevices: [StreamyDevice] {
        DeviceDirectory.shared.others.filter { $0.platform == "macos" }
    }

    /// Whether there is an active remote playback session with a video.
    var hasActiveRemotePlayback: Bool {
        activeState?.hasVideo == true
    }

    // MARK: - Controller (iOS)

    func startWatchingStates() {
        watchingStates = true
        if AccountSync.shared.isRunning { subscribeStates() }
    }

    private func subscribeStates() {
        guard let client = AccountSync.shared.client else { return }
        statesSubscription = client.subscribe(to: "remote:states", onUpdate: { [weak self] (list: [RemotePlaybackState]) in
            guard let self else { return }
            let others = list.filter { $0.deviceId != DeviceDirectory.thisDeviceID }
            self.states = others
            if let selected = self.selectedDeviceID, !others.contains(where: { $0.deviceId == selected }) {
                self.selectedDeviceID = others.first?.deviceId
            }
            self.onStatesChanged?(self.activeState)
        }, onError: { [weak self] _ in
            AccountSync.shared.retrySoon { self?.subscribeStates() }
        })
    }

    func sendCommand(_ action: String, value: Double = 0, to deviceId: String? = nil) async {
        guard let targetId = deviceId ?? activeState?.deviceId else { return }
        guard let client = AccountSync.shared.client else {
            lastError = "Not connected to Streamy."
            return
        }
        applyOptimisticUpdate(deviceId: targetId, action: action, value: value)
        do {
            try await client.callVoid("remote:command", args: [
                "targetDeviceId": targetId,
                "fromDeviceId": DeviceDirectory.thisDeviceID,
                "action": action,
                "value": value,
            ])
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func applyOptimisticUpdate(deviceId: String, action: String, value: Double) {
        guard let index = states.firstIndex(where: { $0.deviceId == deviceId }) else { return }
        var state = states[index]
        let nowMS = Date().timeIntervalSince1970 * 1000.0
        switch action {
        case "toggle":
            state.position = state.estimatedPosition()
            state.playing.toggle()
        case "play":
            state.playing = true
        case "pause":
            state.position = state.estimatedPosition()
            state.playing = false
        case "seek":
            let base = state.estimatedPosition()
            let next = max(0, base + value)
            state.position = state.duration > 0 ? min(state.duration, next) : next
        case "position":
            state.position = state.duration > 0 ? min(state.duration, max(0, value)) : max(0, value)
        case "volume":
            state.volume = min(1, max(0, value))
            state.muted = false
        case "mute":
            state.muted.toggle()
        case "rate":
            state.playbackRate = min(4, max(0.25, value))
        case "captions":
            state.captionsEnabled.toggle()
        case "fullscreen":
            state.inFullscreen.toggle()
        default:
            break
        }
        state.updatedAt = nowMS
        states[index] = state
        onStatesChanged?(activeState)
    }

    // MARK: - Host (macOS)

    func startHostListening() {
        listeningCommands = true
        if AccountSync.shared.isRunning { subscribeCommands() }
    }

    private func subscribeCommands() {
        guard let client = AccountSync.shared.client else { return }
        commandsSubscription = client.subscribe(
            to: "remote:commands",
            args: ["deviceId": DeviceDirectory.thisDeviceID],
            onUpdate: { [weak self] (commands: [RemotePlaybackCommand]) in
                self?.handleIncoming(commands)
            },
            onError: { [weak self] _ in
                AccountSync.shared.retrySoon { self?.subscribeCommands() }
            }
        )
    }

    private func handleIncoming(_ commands: [RemotePlaybackCommand]) {
        guard !commands.isEmpty else { return }
        var toAck: [String] = []
        for cmd in commands {
            toAck.append(cmd.id)
            guard !handledCommandIDs.contains(cmd.id) else { continue }
            handledCommandIDs.insert(cmd.id)
            if handledCommandIDs.count > 256 {
                handledCommandIDs.removeAll(keepingCapacity: true)
                handledCommandIDs.insert(cmd.id)
            }
            onCommand?(cmd.action, cmd.value)
        }
        guard !toAck.isEmpty else { return }
        Task {
            try? await AccountSync.shared.client?.callVoid("remote:ack", args: [
                "deviceId": DeviceDirectory.thisDeviceID,
                "ids": toAck,
            ])
        }
    }

    func publishHostState(
        service: String,
        serviceName: String,
        title: String,
        url: URL?,
        artwork: URL?,
        hasVideo: Bool,
        playing: Bool,
        position: Double,
        duration: Double,
        isLive: Bool,
        volume: Double,
        muted: Bool,
        playbackRate: Double,
        inFullscreen: Bool,
        hasCaptions: Bool,
        captionsEnabled: Bool,
        force: Bool = false
    ) {
        let now = Date()
        let next = RemotePlaybackState(
            deviceId: DeviceDirectory.thisDeviceID,
            deviceName: Self.localDeviceName,
            platform: Self.localPlatform,
            service: service,
            serviceName: serviceName,
            title: title,
            url: url?.absoluteString,
            artwork: artwork?.absoluteString,
            hasVideo: hasVideo,
            playing: playing,
            position: position,
            duration: duration,
            isLive: isLive,
            volume: volume,
            muted: muted,
            playbackRate: playbackRate > 0 ? playbackRate : 1.0,
            inFullscreen: inFullscreen,
            hasCaptions: hasCaptions,
            captionsEnabled: captionsEnabled,
            updatedAt: now.timeIntervalSince1970 * 1000.0
        )

        if !hasVideo {
            if lastPublishedState?.hasVideo == true {
                lastPublishedState = nil
                stopHeartbeat()
                Task { await clearHostState() }
            }
            return
        }

        let significantChange: Bool
        if let prev = lastPublishedState {
            let expectedPos = prev.estimatedPosition(at: now)
            significantChange = force
                || prev.service != next.service
                || prev.title != next.title
                || prev.artwork != next.artwork
                || prev.hasVideo != next.hasVideo
                || prev.playing != next.playing
                || prev.isLive != next.isLive
                || prev.muted != next.muted
                || abs(prev.volume - next.volume) > 0.03
                || abs(prev.playbackRate - next.playbackRate) > 0.01
                || prev.inFullscreen != next.inFullscreen
                || prev.captionsEnabled != next.captionsEnabled
                || prev.hasCaptions != next.hasCaptions
                || abs(prev.duration - next.duration) > 1.0
                || abs(expectedPos - next.position) > 2.5
        } else {
            significantChange = true
        }

        let elapsedSinceLast = now.timeIntervalSince(lastPublishAt)
        guard significantChange || elapsedSinceLast >= 4.0 else { return }

        lastPublishedState = next
        lastPublishAt = now
        startHeartbeatIfNeeded()
        Task { await sendHostState(next) }
    }

    func clearHostState() async {
        lastPublishedState = nil
        stopHeartbeat()
        guard let client = AccountSync.shared.client else { return }
        try? await client.callVoid("remote:clear", args: ["deviceId": DeviceDirectory.thisDeviceID])
    }

    private func sendHostState(_ state: RemotePlaybackState) async {
        guard let client = AccountSync.shared.client else { return }
        var args: [String: Any] = [
            "deviceId": state.deviceId,
            "deviceName": state.deviceName,
            "platform": state.platform,
            "service": state.service,
            "serviceName": state.serviceName,
            "title": state.title,
            "hasVideo": state.hasVideo,
            "playing": state.playing,
            "position": state.position,
            "duration": state.duration,
            "isLive": state.isLive,
            "volume": state.volume,
            "muted": state.muted,
            "playbackRate": state.playbackRate,
            "inFullscreen": state.inFullscreen,
            "hasCaptions": state.hasCaptions,
            "captionsEnabled": state.captionsEnabled,
        ]
        if let url = state.url { args["url"] = url }
        if let artwork = state.artwork { args["artwork"] = artwork }
        try? await client.callVoid("remote:report", args: args)
    }

    private func startHeartbeatIfNeeded() {
        guard heartbeatTask == nil else { return }
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, let self, let state = self.lastPublishedState, state.hasVideo else {
                    self?.heartbeatTask = nil
                    return
                }
                if Date().timeIntervalSince(self.lastPublishAt) >= 12 {
                    var refreshed = state
                    refreshed.position = state.estimatedPosition()
                    refreshed.updatedAt = Date().timeIntervalSince1970 * 1000.0
                    self.lastPublishedState = refreshed
                    self.lastPublishAt = Date()
                    await self.sendHostState(refreshed)
                }
            }
        }
    }

    private func stopHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = nil
    }

    private static var localPlatform: String {
        #if os(macOS)
        "macos"
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios"
        #endif
    }

    private static var localDeviceName: String {
        #if os(macOS)
        Host.current().localizedName ?? "Mac"
        #else
        UIDevice.current.name
        #endif
    }
}
