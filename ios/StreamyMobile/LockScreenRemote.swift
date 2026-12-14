import AVFoundation
import Foundation
import MediaPlayer
import Observation
import UIKit

/// Opt-in iOS Lock Screen & Control Center playback controller for remote Mac playback.
/// Off by default; when enabled and a Mac is playing, claims the Now Playing slot using a silent audio loop
/// so users get Lock Screen play/pause, ±10s seek, scrubbing, title, and artwork just like native players.
@MainActor @Observable
final class LockScreenRemote {
    static let shared = LockScreenRemote()
    static let enabledKey = "lockScreenRemoteEnabled"

    var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            sync(RemotePlaybackController.shared.activeState)
        }
    }

    @ObservationIgnored private var silentPlayer: AVAudioPlayer?
    @ObservationIgnored private var commandTargets: [(MPRemoteCommand, Any)] = []
    @ObservationIgnored private var isActive = false
    @ObservationIgnored private var cachedArtworkURL: URL?
    @ObservationIgnored private var cachedArtwork: MPMediaItemArtwork?
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    @ObservationIgnored private var lastState: RemotePlaybackState?

    private init() {
        self.isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    func sync(_ state: RemotePlaybackState?) {
        lastState = state
        guard isEnabled, let state, state.hasVideo else {
            teardown()
            return
        }
        activateIfNeeded()
        updateNowPlaying(state)
    }

    private func activateIfNeeded() {
        guard !isActive else { return }
        isActive = true

        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)

        if silentPlayer == nil, let wav = Self.makeSilentWAV() {
            if let player = try? AVAudioPlayer(data: wav) {
                player.numberOfLoops = -1
                player.volume = 0.0
                player.prepareToPlay()
                silentPlayer = player
            }
        }
        silentPlayer?.play()
        registerCommands()
    }

    private func teardown() {
        guard isActive || silentPlayer != nil else { return }
        isActive = false
        artworkTask?.cancel()
        artworkTask = nil
        silentPlayer?.stop()
        silentPlayer = nil
        unregisterCommands()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func updateNowPlaying(_ state: RemotePlaybackState) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: state.displayTitle,
            MPMediaItemPropertyArtist: [state.serviceName, state.deviceName].filter { !$0.isEmpty }.joined(separator: " · "),
            MPNowPlayingInfoPropertyIsLiveStream: state.isLive,
            MPNowPlayingInfoPropertyPlaybackRate: state.playing ? max(0.25, state.playbackRate) : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
        ]
        if !state.isLive && state.duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = state.duration
            info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = state.estimatedPosition()
        }
        if let url = state.artworkURL {
            if url == cachedArtworkURL, let cachedArtwork {
                info[MPMediaItemPropertyArtwork] = cachedArtwork
            } else {
                loadArtwork(from: url)
            }
        } else {
            cachedArtworkURL = nil
            cachedArtwork = nil
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = state.playing ? .playing : .paused

        if silentPlayer?.isPlaying != true {
            silentPlayer?.play()
        }
    }

    private func loadArtwork(from url: URL) {
        artworkTask?.cancel()
        cachedArtworkURL = url
        cachedArtwork = nil
        artworkTask = Task { [weak self] in
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  !Task.isCancelled,
                  let image = UIImage(data: data) else { return }
            let artwork = Self.makeArtwork(from: image)
            await MainActor.run {
                guard let self, self.isActive, self.cachedArtworkURL == url else { return }
                self.cachedArtwork = artwork
                if let current = self.lastState, current.hasVideo {
                    var info = MPNowPlayingInfoCenter.default().nowPlayingInfo ?? [:]
                    info[MPMediaItemPropertyArtwork] = artwork
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
                }
            }
        }
    }

    private func registerCommands() {
        guard commandTargets.isEmpty else { return }
        let center = MPRemoteCommandCenter.shared()

        func bind(_ command: MPRemoteCommand, action: String, value: Double = 0) {
            command.isEnabled = true
            let token = Self.addActionTarget(to: command, action: action, value: value)
            commandTargets.append((command, token))
        }

        bind(center.playCommand, action: "play")
        bind(center.pauseCommand, action: "pause")
        bind(center.togglePlayPauseCommand, action: "toggle")

        center.skipBackwardCommand.preferredIntervals = [10]
        center.skipForwardCommand.preferredIntervals = [10]
        bind(center.skipBackwardCommand, action: "seek", value: -10)
        bind(center.skipForwardCommand, action: "seek", value: 10)

        center.changePlaybackPositionCommand.isEnabled = true
        let seekToken = Self.addSeekTarget(to: center.changePlaybackPositionCommand)
        commandTargets.append((center.changePlaybackPositionCommand, seekToken))
    }

    /// Created in a `nonisolated` context so MediaPlayer can invoke the handler on its background queue under Swift 6.
    private nonisolated static func makeArtwork(from image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    private nonisolated static func addActionTarget(to command: MPRemoteCommand, action: String, value: Double) -> Any {
        command.addTarget { _ in
            Task { @MainActor in
                await RemotePlaybackController.shared.sendCommand(action, value: value)
            }
            return .success
        }
    }

    private nonisolated static func addSeekTarget(to command: MPChangePlaybackPositionCommand) -> Any {
        command.addTarget { event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let target = posEvent.positionTime
            Task { @MainActor in
                await RemotePlaybackController.shared.sendCommand("position", value: target)
            }
            return .success
        }
    }

    private func unregisterCommands() {
        for (command, token) in commandTargets {
            command.removeTarget(token)
            command.isEnabled = false
        }
        commandTargets.removeAll()
    }

    /// Generates a tiny 1-second silent 8 kHz 8-bit mono PCM WAV in memory.
    private static func makeSilentWAV() -> Data? {
        let sampleRate: UInt32 = 8000
        let numSamples: UInt32 = sampleRate
        let dataSize: UInt32 = numSamples
        let chunkSize: UInt32 = 36 + dataSize

        var data = Data(capacity: Int(44 + dataSize))
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: "RIFF".utf8)
        appendLE(chunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16))        // Subchunk1Size
        appendLE(UInt16(1))         // PCM
        appendLE(UInt16(1))         // Mono
        appendLE(sampleRate)        // SampleRate
        appendLE(sampleRate)        // ByteRate
        appendLE(UInt16(1))         // BlockAlign
        appendLE(UInt16(8))         // BitsPerSample
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize)
        data.append(Data(repeating: 0x80, count: Int(dataSize))) // 8-bit unsigned PCM silence is 128 (0x80)
        return data
    }
}
