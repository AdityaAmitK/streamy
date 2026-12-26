import ExtensionFoundation
import Foundation
import NowPlaying
import Observation

/// Runs the Lock Screen and Control Center controls for a video playing on another device. iOS starts it when a
/// button is pressed or the backend pushes a change, without opening Streamy.
@main
struct StreamyRemoteExtension: RemoteMediaSessionExtension {
    var configuration: RemoteMediaSessionExtensionConfiguration<Self> {
        RemoteMediaSessionExtensionConfiguration(extension: self)
    }

    func session(_ attributes: RemoteMediaAttributes) async throws -> RemoteVideoSession {
        RemoteVideoSession(attributes)
    }
}

@MainActor @Observable
final class RemoteVideoSession: RemoteMediaSessionRepresentable {
    nonisolated let id: String
    private var attributes: RemoteMediaAttributes
    @ObservationIgnored private var registeredToken: Data?

    init(_ attributes: RemoteMediaAttributes) {
        id = attributes.id
        self.attributes = attributes
        Task { [weak self] in
            await self?.registerForPushes()
            guard let updates = self?.pushTokenUpdates else { return }
            for await _ in updates { await self?.registerForPushes() }
        }
    }

    func update(_ attributes: RemoteMediaAttributes) {
        self.attributes = attributes
        // iOS may have suspended the extension before the token reached the backend.
        if registeredToken != pushToken { Task { await registerForPushes() } }
    }

    var content: (any MediaContentRepresentable)? {
        let artwork = attributes.artwork.flatMap(URL.init(string:)).map { url in
            Artwork(id: url.absoluteString) { _ in
                try ArtworkRepresentation(data: await URLSession.shared.data(from: url).0)
            }
        }
        let duration: MediaDuration? = attributes.isLive ? .live : attributes.duration > 0 ? .finite(attributes.duration) : nil
        return GenericContent(id: "\(id)|\(attributes.serviceName)|\(attributes.title)", title: attributes.title,
                              subtitle: attributes.serviceName, type: .video, duration: duration, artwork: artwork)
    }

    var playbackSnapshot: MediaPlaybackSnapshot? {
        MediaPlaybackSnapshot(state: attributes.playing ? .playing(rate: Float(attributes.playbackRate)) : .paused,
                              elapsedTime: attributes.isLive ? nil : attributes.position,
                              timestamp: Date(timeIntervalSince1970: attributes.updatedAt / 1000))
    }

    var commands: [MediaCommand] {
        var commands: [MediaCommand] = [
            .play { try await self.setPlaying(true) },
            .pause { try await self.setPlaying(false) },
            .togglePlayPause { try await self.setPlaying(!self.attributes.playing) },
        ]
        if !attributes.isLive, attributes.duration > 0 {
            commands += [
                .skipBackward { try await self.skip(-$0) },
                .skipForward { try await self.skip($0) },
                .seekToPosition { position in
                    try await self.send("position", position)
                    self.moved(to: position)
                },
            ]
        }
        return commands
    }

    var devices: [MediaDevice] {
        let type: MediaDevice.DeviceType = switch attributes.platform {
        case "ipados": .tablet
        case "ios", "android": .phone
        default: .laptop
        }
        return [MediaDevice(id: id, name: attributes.deviceName, type: type, capabilities: [
            .absoluteVolume(Float(attributes.volume)) { level in try await self.setVolume(Double(level)) },
        ])]
    }

    // MARK: Commands

    /// Each command shows its result at once; the playing device's next report corrects it if needed.
    private func setPlaying(_ playing: Bool) async throws {
        try await send(playing ? "play" : "pause")
        moved(to: attributes.position(at: .now))
        attributes.playing = playing
    }

    private func skip(_ seconds: TimeInterval) async throws {
        try await send("seek", seconds)
        moved(to: attributes.position(at: .now) + seconds)
    }

    private func setVolume(_ level: Double) async throws {
        try await send("volume", level)
        attributes.volume = level
    }

    private func moved(to position: Double) {
        attributes.position = min(max(0, position), attributes.duration > 0 ? attributes.duration : .infinity)
        attributes.updatedAt = Date.now.timeIntervalSince1970 * 1000
    }

    private func send(_ action: String, _ value: Double = 0) async throws {
        try await call("remote:command", ["targetDeviceId": id, "action": action, "value": value])
        // The backend keeps push tokens in memory, so this also restores updates after it restarts.
        Task { await registerForPushes() }
    }

    // MARK: Backend

    private func registerForPushes() async {
        guard let pushToken else { return }
        do {
            // iOS issues production tokens for remote media sessions even in development builds.
            try await call("remote:watch", ["deviceId": id, "token": pushToken.map { String(format: "%02x", $0) }.joined(),
                                            "topic": "com.aditya.streamy.mobile", "environment": "production"])
            registeredToken = pushToken
        } catch {
            registeredToken = nil
        }
    }

    private func call(_ function: String, _ arguments: [String: Any]) async throws {
        guard let api = StreamyRelay.apiURL, let token = await StreamyAccount.shared.validAccessToken() else {
            throw URLError(.userAuthenticationRequired)
        }
        var request = URLRequest(url: api.appendingPathComponent("v1/rpc"), timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["fn": function, "args": arguments])
        let (_, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
    }
}
