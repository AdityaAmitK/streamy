import Foundation
import NowPlaying
import Observation
import OSLog

/// Opt-in Lock Screen and Control Center controls for a video playing on another device, such as a Mac.
/// It is published as a remote media session: the iPhone plays no audio of its own, so AirPods stay with the device
/// that is really playing. The StreamyRemote extension handles the buttons and Streamy's backend pushes changes while
/// the app is closed.
@MainActor @Observable
final class LockScreenRemote {
    static let shared = LockScreenRemote()
    private static let enabledKey = "lockScreenRemoteEnabled"

    /// Remote media sessions need iOS 27. Earlier versions only offer these controls to an app that plays audio itself.
    static var isSupported: Bool {
        if #available(iOS 27, *) { true } else { false }
    }

    var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledKey)
            sync(RemotePlaybackController.shared.activeState)
        }
    }

    @ObservationIgnored private var wanted: RemotePlaybackState?
    @ObservationIgnored private var worker: Task<Void, Never>?
    /// The last published `RemoteMediaAttributes`; stored untyped because the type needs iOS 27.
    @ObservationIgnored private var shown: Any?

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
    }

    func sync(_ state: RemotePlaybackState?) {
        guard #available(iOS 27, *) else { return }
        wanted = isEnabled && state?.hasVideo == true ? state : nil
        guard worker == nil else { return }
        worker = Task {
            // Changes that arrive while one is being published are picked up by the next pass.
            var published: RemotePlaybackState?
            repeat {
                published = wanted
                await publish(published.map(RemoteMediaAttributes.init))
            } while wanted != published
            worker = nil
        }
    }

    @available(iOS 27, *)
    private func publish(_ attributes: RemoteMediaAttributes?) async {
        if let attributes, let shown = shown as? RemoteMediaAttributes, !attributes.needsUpdate(from: shown) { return }
        do {
            let sessions = try await RemoteMediaSession<RemoteMediaAttributes>.sessions()
            for session in sessions where session.id != attributes?.id { try await session.end() }
            if let attributes {
                if let session = sessions.first(where: { $0.id == attributes.id }) {
                    try await session.update(attributes)
                } else {
                    let session = try await RemoteMediaSession.start(attributes: attributes)
                    // Without this the controls still appear in Control Center.
                    try? await session.requestToBecomeSystemPrimary()
                }
            }
            shown = attributes
        } catch {
            shown = nil
            Logger(subsystem: "com.aditya.streamy", category: "LockScreen")
                .error("Lock Screen controls failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

@available(iOS 27, *)
private extension RemoteMediaAttributes {
    init(_ state: RemotePlaybackState) {
        self.init(id: state.deviceId, deviceName: state.deviceName, platform: state.platform, serviceName: state.serviceName,
                  title: state.displayTitle, artwork: state.artworkURL?.absoluteString, playing: state.playing,
                  position: state.position, duration: state.duration, isLive: state.isLive, volume: state.volume,
                  playbackRate: state.playbackRate, updatedAt: state.updatedAt)
    }
}
